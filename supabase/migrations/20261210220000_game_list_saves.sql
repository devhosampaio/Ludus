begin;
create table public.game_list_saves (
  user_id uuid not null references auth.users(id) on delete cascade,
  list_id uuid not null references public.game_lists(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (user_id, list_id)
);
create index game_list_saves_list_id_idx on public.game_list_saves(list_id);
alter table public.game_list_saves enable row level security;
revoke all on public.game_list_saves from anon, authenticated;
grant select, insert, delete on public.game_list_saves to authenticated;
create policy "Read own saved lists" on public.game_list_saves for select to authenticated
using ((select auth.uid()) = user_id);
create policy "Save accessible lists" on public.game_list_saves for insert to authenticated
with check ((select auth.uid()) = user_id and exists (
  select 1 from public.game_lists l where l.id = list_id
  and (l.is_public = true or l.user_id = (select auth.uid()))
));
create policy "Remove own saved lists" on public.game_list_saves for delete to authenticated
using ((select auth.uid()) = user_id);
commit;