-- 黄黄每日天气提醒 · 社交功能 Supabase schema
-- 项目 URL: https://czinxkaqnpdppgbeprib.supabase.co
-- 说明:
--   * 注册走 Supabase Auth，App 端把手机号映射成 phone@huanghuang.app 邮箱，
--     密码由用户设置，无短信验证码。
--   * 本文件不包含任何 key。publishable key 只放 App 端配置，不要写进 SQL。
--   * 聊天记录不可删除: messages / conversation_members 不给 update/delete 策略，
--     也不授予 update/delete 权限。
--   * 尽量幂等，可重复执行: create table if not exists、drop policy if exists 后重建。

begin;

create extension if not exists pgcrypto;

-- ---------------------------------------------------------------------------
-- Tables
-- ---------------------------------------------------------------------------

create table if not exists public.profiles (
    id         uuid primary key references auth.users (id) on delete cascade,
    phone      text not null unique,
    nickname   text not null default '',
    created_at timestamptz not null default now()
);

create table if not exists public.friendships (
    id         uuid primary key default gen_random_uuid(),
    requester  uuid not null references public.profiles (id) on delete cascade,
    addressee  uuid not null references public.profiles (id) on delete cascade,
    status     text not null default 'pending'
               check (status in ('pending', 'accepted')),
    created_at timestamptz not null default now(),
    check (requester <> addressee),
    unique (requester, addressee)
);

-- 同一对用户只允许一条好友关系（正反方向都算同一对）。
create unique index if not exists friendships_unique_pair_idx
    on public.friendships (
        least(requester, addressee),
        greatest(requester, addressee)
    );

create table if not exists public.conversations (
    id         uuid primary key default gen_random_uuid(),
    type       text not null check (type in ('direct', 'group')),
    title      text not null default '',
    created_by uuid not null references public.profiles (id) on delete cascade,
    created_at timestamptz not null default now()
);

create table if not exists public.conversation_members (
    conversation_id uuid not null references public.conversations (id) on delete cascade,
    user_id         uuid not null references public.profiles (id) on delete cascade,
    joined_at       timestamptz not null default now(),
    primary key (conversation_id, user_id)
);

create table if not exists public.messages (
    id              uuid primary key default gen_random_uuid(),
    conversation_id uuid not null references public.conversations (id) on delete cascade,
    sender          uuid not null references public.profiles (id) on delete cascade,
    kind            text not null check (kind in ('text', 'voice')),
    body            text,
    audio_url       text,
    duration        double precision,
    created_at      timestamptz not null default now(),
    check (
        (kind = 'text'  and body is not null and length(trim(body)) > 0)
        or
        (kind = 'voice' and audio_url is not null and length(trim(audio_url)) > 0)
    )
);

create index if not exists friendships_requester_idx
    on public.friendships (requester);
create index if not exists friendships_addressee_idx
    on public.friendships (addressee);
create index if not exists conversation_members_user_idx
    on public.conversation_members (user_id);
create index if not exists messages_conversation_created_idx
    on public.messages (conversation_id, created_at);
create index if not exists messages_sender_idx
    on public.messages (sender);

-- ---------------------------------------------------------------------------
-- Helper: 是否为某会话成员
-- security definer 绕过 RLS，避免 conversation_members 策略自引用导致无限递归。
-- ---------------------------------------------------------------------------

create or replace function public.is_conversation_member(conv_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
    select exists (
        select 1
        from public.conversation_members
        where conversation_id = conv_id
          and user_id = auth.uid()
    );
$$;

revoke all on function public.is_conversation_member(uuid) from public;
grant execute on function public.is_conversation_member(uuid) to authenticated;

-- ---------------------------------------------------------------------------
-- Row Level Security
-- ---------------------------------------------------------------------------

alter table public.profiles             enable row level security;
alter table public.friendships          enable row level security;
alter table public.conversations        enable row level security;
alter table public.conversation_members enable row level security;
alter table public.messages             enable row level security;

-- 表级权限（RLS 策略在此基础上再过滤行）。
-- 注意: messages / conversation_members 故意不给 update/delete。
grant select, insert, update on public.profiles             to authenticated;
grant select, insert, update on public.friendships          to authenticated;
grant select, insert, update on public.conversations        to authenticated;
grant select, insert         on public.conversation_members to authenticated;
grant select, insert         on public.messages             to authenticated;

-- profiles: 登录用户可读全部（按手机号找好友需要），只能写自己那行。
drop policy if exists "profiles_select_authenticated" on public.profiles;
create policy "profiles_select_authenticated"
    on public.profiles
    for select
    to authenticated
    using (true);

drop policy if exists "profiles_insert_own" on public.profiles;
create policy "profiles_insert_own"
    on public.profiles
    for insert
    to authenticated
    with check (auth.uid() = id);

drop policy if exists "profiles_update_own" on public.profiles;
create policy "profiles_update_own"
    on public.profiles
    for update
    to authenticated
    using (auth.uid() = id)
    with check (auth.uid() = id);

-- friendships: 参与者可读；只能以自己为 requester 发起；参与者可改状态（同意）。
drop policy if exists "friendships_select_participant" on public.friendships;
create policy "friendships_select_participant"
    on public.friendships
    for select
    to authenticated
    using (auth.uid() = requester or auth.uid() = addressee);

drop policy if exists "friendships_insert_as_requester" on public.friendships;
create policy "friendships_insert_as_requester"
    on public.friendships
    for insert
    to authenticated
    with check (auth.uid() = requester);

drop policy if exists "friendships_update_participant" on public.friendships;
create policy "friendships_update_participant"
    on public.friendships
    for update
    to authenticated
    using (auth.uid() = requester or auth.uid() = addressee)
    with check (auth.uid() = requester or auth.uid() = addressee);

-- conversations: 成员可读（创建者加成员前也能读到自己刚建的会话）；
-- 登录用户可建会话（created_by 必须是自己）；成员可改标题等。
drop policy if exists "conversations_select_member" on public.conversations;
create policy "conversations_select_member"
    on public.conversations
    for select
    to authenticated
    using (
        created_by = auth.uid()
        or public.is_conversation_member(id)
    );

drop policy if exists "conversations_insert_authenticated" on public.conversations;
create policy "conversations_insert_authenticated"
    on public.conversations
    for insert
    to authenticated
    with check (created_by = auth.uid());

drop policy if exists "conversations_update_member" on public.conversations;
create policy "conversations_update_member"
    on public.conversations
    for update
    to authenticated
    using (public.is_conversation_member(id))
    with check (public.is_conversation_member(id));

-- conversation_members: 成员可读成员名单；登录用户可加成员（简化）。
-- 不给 update/delete: 不能退群删记录，聊天记录保持完整。
drop policy if exists "conversation_members_select_member" on public.conversation_members;
create policy "conversation_members_select_member"
    on public.conversation_members
    for select
    to authenticated
    using (
        user_id = auth.uid()
        or public.is_conversation_member(conversation_id)
    );

drop policy if exists "conversation_members_insert_authenticated" on public.conversation_members;
create policy "conversation_members_insert_authenticated"
    on public.conversation_members
    for insert
    to authenticated
    with check (true);

-- messages: 成员可读；成员可以自己身份发消息。
-- 不给 update/delete: 聊天记录不可修改、不可删除。
drop policy if exists "messages_select_member" on public.messages;
create policy "messages_select_member"
    on public.messages
    for select
    to authenticated
    using (public.is_conversation_member(conversation_id));

drop policy if exists "messages_insert_member_as_sender" on public.messages;
create policy "messages_insert_member_as_sender"
    on public.messages
    for insert
    to authenticated
    with check (
        sender = auth.uid()
        and public.is_conversation_member(conversation_id)
    );

-- ---------------------------------------------------------------------------
-- Realtime: messages 变更推送给订阅的成员
-- ---------------------------------------------------------------------------

do $$
begin
    if not exists (
        select 1
        from pg_publication_tables
        where pubname = 'supabase_realtime'
          and schemaname = 'public'
          and tablename = 'messages'
    ) then
        alter publication supabase_realtime add table public.messages;
    end if;
exception
    when duplicate_object then
        null;
end
$$;

-- ---------------------------------------------------------------------------
-- Storage: 语音消息 bucket
-- public bucket + 公开可读策略；登录用户可上传。
-- 不给 update/delete: 语音文件不可删（上传请用唯一路径，不要 upsert）。
-- ---------------------------------------------------------------------------

insert into storage.buckets (id, name, public)
values ('voice', 'voice', true)
on conflict (id) do update set public = true;

drop policy if exists "voice_public_read" on storage.objects;
create policy "voice_public_read"
    on storage.objects
    for select
    to public
    using (bucket_id = 'voice');

drop policy if exists "voice_authenticated_upload" on storage.objects;
create policy "voice_authenticated_upload"
    on storage.objects
    for insert
    to authenticated
    with check (bucket_id = 'voice');

commit;
