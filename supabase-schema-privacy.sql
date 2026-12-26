-- 黄黄每日天气提醒 · 隐私收紧增量 SQL（在 supabase-schema.sql 和
-- supabase-schema-calls.sql 之后运行，可重复执行）
-- 内容:
--   1. voice bucket 改私密：公开链接失效，语音播放改走登录 token 签的临时链接。
--   2. profiles 不再全公开：登录用户只能读自己、好友（含待同意申请）和
--      同会话成员的资料，不能再拉全量手机号列表。
--   3. 新增两个 RPC: search_profile_by_phone（按手机号精确找好友）、
--      profiles_by_ids（按 id 批量查昵称，只返回有关系的人）。
-- 顺序提醒: 先把 App 更新到带隐私修复的版本，再跑本文件。
--   新版 App 在本文件跑之前也能用（RPC 不存在时回退旧直查，签名链接对
--   public bucket 同样可用）；旧版 App 在本文件跑之后加不了新好友、
--   旧语音公开链接也播不了。

begin;

-- ---------------------------------------------------------------------------
-- 1. voice bucket 改私密 + storage.objects 策略
--    登录用户可上传、可读取（签名临时链接靠 select 策略放行）；
--    不给 update/delete: 语音文件不可改、不可删。
-- ---------------------------------------------------------------------------

insert into storage.buckets (id, name, public)
values ('voice', 'voice', false)
on conflict (id) do update set public = false;

drop policy if exists "voice_public_read" on storage.objects;
drop policy if exists "voice_authenticated_read" on storage.objects;
create policy "voice_authenticated_read"
    on storage.objects
    for select
    to authenticated
    using (bucket_id = 'voice');

drop policy if exists "voice_authenticated_upload" on storage.objects;
create policy "voice_authenticated_upload"
    on storage.objects
    for insert
    to authenticated
    with check (bucket_id = 'voice');

-- 确保没有 update/delete 策略（历史版本若建过，一并去掉）
drop policy if exists "voice_authenticated_update" on storage.objects;
drop policy if exists "voice_authenticated_delete" on storage.objects;
drop policy if exists "voice_public_update" on storage.objects;
drop policy if exists "voice_public_delete" on storage.objects;

-- ---------------------------------------------------------------------------
-- 2. profiles select 收紧
--    只能读: 自己 / 好友关系参与者（含 pending，申请列表要显示对方昵称）/
--    同一个会话的成员（群聊昵称、通知发件人）。
--    insert/update 策略不变（只能写自己那行，见 supabase-schema.sql）。
-- ---------------------------------------------------------------------------

drop policy if exists "profiles_select_authenticated" on public.profiles;
drop policy if exists "profiles_select_own_or_related" on public.profiles;
create policy "profiles_select_own_or_related"
    on public.profiles
    for select
    to authenticated
    using (
        auth.uid() = id
        or exists (
            select 1
            from public.friendships f
            where (f.requester = auth.uid() and f.addressee = profiles.id)
               or (f.addressee = auth.uid() and f.requester = profiles.id)
        )
        or exists (
            select 1
            from public.conversation_members mine
            join public.conversation_members theirs
              on theirs.conversation_id = mine.conversation_id
            where mine.user_id = auth.uid()
              and theirs.user_id = profiles.id
        )
    );

-- ---------------------------------------------------------------------------
-- 3. RPC: 按手机号精确找好友 / 按 id 批量查资料
--    security definer 绕过 profiles 的 RLS，但函数内自己把关:
--    search 只做精确手机号匹配（加好友必需，查不到全量列表）；
--    profiles_by_ids 只返回自己、好友（含 pending）、同会话成员。
-- ---------------------------------------------------------------------------

create or replace function public.search_profile_by_phone(p_phone text)
returns table (id uuid, phone text, nickname text, created_at timestamptz)
language sql
stable
security definer
set search_path = public
as $$
    select p.id, p.phone, p.nickname, p.created_at
    from public.profiles p
    where p.phone = p_phone
    limit 1;
$$;

revoke all on function public.search_profile_by_phone(text) from public;
grant execute on function public.search_profile_by_phone(text) to authenticated;

create or replace function public.profiles_by_ids(p_ids uuid[])
returns table (id uuid, phone text, nickname text, created_at timestamptz)
language sql
stable
security definer
set search_path = public
as $$
    select p.id, p.phone, p.nickname, p.created_at
    from public.profiles p
    where p.id = any (p_ids)
      and (
          p.id = auth.uid()
          or exists (
              select 1
              from public.friendships f
              where (f.requester = auth.uid() and f.addressee = p.id)
                 or (f.addressee = auth.uid() and f.requester = p.id)
          )
          or exists (
              select 1
              from public.conversation_members mine
              join public.conversation_members theirs
                on theirs.conversation_id = mine.conversation_id
              where mine.user_id = auth.uid()
                and theirs.user_id = p.id
          )
      );
$$;

revoke all on function public.profiles_by_ids(uuid[]) from public;
grant execute on function public.profiles_by_ids(uuid[]) to authenticated;

commit;
