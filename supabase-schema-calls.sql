-- 黄黄每日天气提醒 · 通话信令增量 SQL（在 supabase-schema.sql 之后运行，可重复执行）
begin;

create table if not exists public.call_signals (
    id              uuid primary key default gen_random_uuid(),
    conversation_id uuid not null references public.conversations (id) on delete cascade,
    sender          uuid not null references public.profiles (id) on delete cascade,
    kind            text not null check (kind in ('ring', 'offer', 'answer', 'ice', 'end')),
    payload         text not null default '{}',
    created_at      timestamptz not null default now()
);

create index if not exists call_signals_conversation_created_idx
    on public.call_signals (conversation_id, created_at);
create index if not exists call_signals_kind_created_idx
    on public.call_signals (kind, created_at desc);

alter table public.call_signals enable row level security;
grant select, insert on public.call_signals to authenticated;

drop policy if exists "call_signals_select_member" on public.call_signals;
create policy "call_signals_select_member"
    on public.call_signals
    for select
    to authenticated
    using (public.is_conversation_member(conversation_id));

drop policy if exists "call_signals_insert_member_as_sender" on public.call_signals;
create policy "call_signals_insert_member_as_sender"
    on public.call_signals
    for insert
    to authenticated
    with check (
        sender = auth.uid()
        and public.is_conversation_member(conversation_id)
    );

do $$
begin
    if not exists (
        select 1 from pg_publication_tables
        where pubname = 'supabase_realtime'
          and schemaname = 'public'
          and tablename = 'call_signals'
    ) then
        alter publication supabase_realtime add table public.call_signals;
    end if;
exception when duplicate_object then null;
end
$$;

commit;
