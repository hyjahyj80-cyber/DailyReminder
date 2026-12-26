-- 每日天气提醒 · 生活页增量 SQL（在 supabase-schema.sql 之后运行，可重复执行）
-- 内容: 新建 life_items 表（待办 / 买菜清单 / 快递取件码）。
-- 共享规则: 本人可读写自己的条目；已互加好友（friendships.status = 'accepted'）
--           的对方账号也能看见并勾选/删除，方便两个人共用一份清单。
-- 顺序提醒: 先把 App 更新到带生活页的版本，再跑本文件也可以；
--           没跑本文件时生活页会提示后台还没建好，跑完刷新即可。

begin;

create extension if not exists pgcrypto;

-- ---------------------------------------------------------------------------
-- Table
-- ---------------------------------------------------------------------------

create table if not exists public.life_items (
    id         uuid primary key default gen_random_uuid(),
    owner_id   uuid not null references public.profiles (id) on delete cascade,
    kind       text not null check (kind in ('todo', 'grocery', 'pickup')),
    title      text not null check (length(trim(title)) > 0),
    detail     text not null default '',
    done       boolean not null default false,
    created_at timestamptz not null default now()
);

create index if not exists life_items_owner_idx
    on public.life_items (owner_id);
create index if not exists life_items_kind_created_idx
    on public.life_items (kind, created_at desc);

-- ---------------------------------------------------------------------------
-- Helper: 当前登录用户能否访问某人的生活清单
-- 本人，或与本人互加好友（accepted）的人。
-- security definer 绕过 friendships 的 RLS，避免策略里查 friendships
-- 又被 friendships 自己的策略过滤导致判断不准。
-- ---------------------------------------------------------------------------

create or replace function public.can_access_life_items(p_owner uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
    select p_owner = auth.uid()
        or exists (
            select 1
            from public.friendships f
            where f.status = 'accepted'
              and (
                  (f.requester = auth.uid() and f.addressee = p_owner)
                  or (f.addressee = auth.uid() and f.requester = p_owner)
              )
        );
$$;

revoke all on function public.can_access_life_items(uuid) from public;
grant execute on function public.can_access_life_items(uuid) to authenticated;

-- ---------------------------------------------------------------------------
-- Row Level Security
-- ---------------------------------------------------------------------------

alter table public.life_items enable row level security;

grant select, insert, update, delete on public.life_items to authenticated;

-- 读: 自己 + 好友的条目
drop policy if exists "life_items_select_own_or_friend" on public.life_items;
create policy "life_items_select_own_or_friend"
    on public.life_items
    for select
    to authenticated
    using (public.can_access_life_items(owner_id));

-- 写: 只能以自己身份添加（好友能看见，但不能冒充你添加）
drop policy if exists "life_items_insert_own" on public.life_items;
create policy "life_items_insert_own"
    on public.life_items
    for insert
    to authenticated
    with check (owner_id = auth.uid());

-- 改（勾选完成等）: 自己 + 好友的条目都能改，改完仍须在可访问范围内
drop policy if exists "life_items_update_own_or_friend" on public.life_items;
create policy "life_items_update_own_or_friend"
    on public.life_items
    for update
    to authenticated
    using (public.can_access_life_items(owner_id))
    with check (public.can_access_life_items(owner_id));

-- 删: 自己 + 好友的条目都能删（清单类数据，删掉是正常操作）
drop policy if exists "life_items_delete_own_or_friend" on public.life_items;
create policy "life_items_delete_own_or_friend"
    on public.life_items
    for delete
    to authenticated
    using (public.can_access_life_items(owner_id));

-- ---------------------------------------------------------------------------
-- Realtime（可选）: 条目变更推送给订阅端
-- ---------------------------------------------------------------------------

do $$
begin
    if not exists (
        select 1
        from pg_publication_tables
        where pubname = 'supabase_realtime'
          and schemaname = 'public'
          and tablename = 'life_items'
    ) then
        alter publication supabase_realtime add table public.life_items;
    end if;
exception
    when duplicate_object then
        null;
end
$$;

commit;
