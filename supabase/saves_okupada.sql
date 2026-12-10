-- Horta Okupada beta: the game is saved online, so a player can continue from any device.
-- Run once in the Supabase SQL editor. Safe to run again.
create table if not exists public.beta_saves (
  seat_id bigint primary key references public.beta_seats(id) on delete cascade,
  save text not null,
  saved_at bigint not null default 0,
  updated_at timestamptz not null default now()
);
alter table public.beta_saves add column if not exists score bigint not null default 0;
alter table public.beta_saves enable row level security;
revoke all on public.beta_saves from anon, authenticated;

create or replace function public.beta_save_put(p_token text, p_save text, p_at bigint)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare s public.beta_seats := public.beta_seat_by_token(p_token); sc bigint;
begin
  if s.id is null then return json_build_object('ok', false); end if;
  if length(coalesce(p_save,'')) < 10 or length(p_save) > 900000 then raise exception 'bad_save'; end if;
  -- progress score: level first, then experience. A save with less progress never replaces one with more.
  begin sc := coalesce((p_save::jsonb->>'lvl')::bigint, 0) * 10000000 + coalesce((p_save::jsonb->>'xp')::numeric::bigint, 0); exception when others then sc := 0; end;
  insert into public.beta_saves(seat_id, save, saved_at, score, updated_at) values (s.id, p_save, coalesce(p_at,0), sc, now())
  on conflict (seat_id) do update set save = excluded.save, saved_at = excluded.saved_at, score = excluded.score, updated_at = now()
  where excluded.score >= public.beta_saves.score;
  return json_build_object('ok', true);
end $$;

create or replace function public.beta_save_get(p_token text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare s public.beta_seats := public.beta_seat_by_token(p_token);
begin
  if s.id is null then return json_build_object('ok', false); end if;
  return json_build_object('ok', true,
    'save', (select save from public.beta_saves where seat_id = s.id),
    'at', (select saved_at from public.beta_saves where seat_id = s.id),
    'state', (select state from public.beta_state where seat_id = s.id),
    'look', (select look from public.world_players where seat_id = s.id),
    'hist', json_build_object(
      'lvl', (select max((data->>'lv')::int) from public.beta_events where seat_id = s.id and ev = 'lvl'),
      'done', coalesce((select json_agg(distinct data->>'id') from public.beta_events where seat_id = s.id and ev = 'q_done'), '[]'::json),
      'sk', coalesce((select json_object_agg(k, lv) from (select data->>'k' as k, max((data->>'lv')::int) as lv from public.beta_events where seat_id = s.id and ev = 'sklv' group by 1) x), '{}'::json),
      'ent', (select ent from public.world_players where seat_id = s.id)));
end $$;

grant execute on function public.beta_save_put(text, text, bigint), public.beta_save_get(text) to anon, authenticated;
select 'ok' as saves;
