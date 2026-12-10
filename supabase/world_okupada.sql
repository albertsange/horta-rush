-- Horta Okupada shared world for the beta: houses, entity points and players on the street.
-- Run once in the Supabase SQL editor. Safe to run again.

create table if not exists public.world_houses (
  id text primary key,
  own text,
  pan int not null default 0,
  bar int not null default 0,
  lit int not null default 0,
  balc int not null default 0,
  store int not null default 0,
  sht bigint not null default 0,
  val int not null default 1,
  by_name text,
  seq bigint not null default 0,
  updated_at timestamptz not null default now()
);
create sequence if not exists public.world_seq;
create index if not exists world_houses_seq on public.world_houses (seq);

create table if not exists public.world_ents (
  ent text primary key,
  pts double precision not null default 0
);

create table if not exists public.world_players (
  seat_id bigint primary key references public.beta_seats(id) on delete cascade,
  name text,
  ent text,
  x real, y real, dir int, out boolean, lvl int,
  look jsonb,
  t timestamptz not null default now()
);

alter table public.world_houses enable row level security;
alter table public.world_ents enable row level security;
alter table public.world_players enable row level security;
revoke all on public.world_houses, public.world_ents, public.world_players from anon, authenticated;

-- One call every few seconds: my position and my house changes go up; everyone else's come down.
create or replace function public.world_sync(p_token text, p_me jsonb, p_since bigint, p_ops jsonb)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare s public.beta_seats := public.beta_seat_by_token(p_token); o jsonb; nops int := 0; last timestamptz; mins int; ents text[] := array['xango','reducte','horteres','queixal','sanfran','castell','diables','arraner'];
begin
  if s.id is null then return json_build_object('ok', false); end if;
  if p_me is not null and length(p_me::text) < 4000 then
    insert into public.world_players(seat_id, name, ent, x, y, dir, out, lvl, look, t)
    values (s.id, s.name, p_me->>'ent', (p_me->>'x')::real, (p_me->>'y')::real, coalesce((p_me->>'dir')::int, 0), coalesce((p_me->>'out')::boolean, true), coalesce((p_me->>'lvl')::int, 1), p_me->'look', now())
    on conflict (seat_id) do update set name = excluded.name, ent = excluded.ent, x = excluded.x, y = excluded.y, dir = excluded.dir, out = excluded.out, lvl = excluded.lvl, look = excluded.look, t = now();
  end if;
  if jsonb_typeof(p_ops) = 'array' then
    for o in select * from jsonb_array_elements(p_ops) loop
      nops := nops + 1; exit when nops > 60;
      if (o->>'own') is not null and not ((o->>'own') = any(ents)) then continue; end if;
      insert into public.world_houses(id, own, pan, bar, lit, balc, store, sht, val, by_name, seq, updated_at)
      values (left(o->>'id', 40), o->>'own', coalesce((o->>'pan')::int,0), coalesce((o->>'bar')::int,0), coalesce((o->>'lit')::int,0), coalesce((o->>'balc')::int,0), coalesce((o->>'store')::int,0), coalesce((o->>'sht')::bigint,0), greatest(1, least(10, coalesce((o->>'val')::int,1))), s.name, nextval('public.world_seq'), now())
      on conflict (id) do update set own = excluded.own, pan = excluded.pan, bar = excluded.bar, lit = excluded.lit, balc = excluded.balc, store = excluded.store, sht = excluded.sht, val = excluded.val, by_name = excluded.by_name, seq = excluded.seq, updated_at = now();
    end loop;
  end if;
  -- every minute, each house gives points to the entity that holds it
  select t into last from public.beta_meta where k = 'wpts';
  if last is null then insert into public.beta_meta(k, t) values ('wpts', now()) on conflict (k) do update set t = now();
  elsif last < now() - interval '60 seconds' then
    perform pg_advisory_xact_lock(4244);
    select t into last from public.beta_meta where k = 'wpts';
    mins := least(30, floor(extract(epoch from (now() - last)) / 60)::int);
    if mins >= 1 then
      insert into public.world_ents(ent, pts)
      select own, sum(val + pan + lit) * mins from public.world_houses where own is not null group by own
      on conflict (ent) do update set pts = public.world_ents.pts + excluded.pts;
      update public.beta_meta set t = last + make_interval(mins => mins) where k = 'wpts';
    end if;
  end if;
  return json_build_object('ok', true,
    'seq', coalesce((select max(seq) from public.world_houses), 0),
    'houses', coalesce((select json_agg(json_build_object('id',id,'own',own,'pan',pan,'bar',bar,'lit',lit,'balc',balc,'store',store,'sht',sht,'by',by_name)) from public.world_houses where seq > coalesce(p_since, 0)), '[]'::json),
    'players', coalesce((select json_agg(json_build_object('id',seat_id,'name',name,'ent',ent,'x',x,'y',y,'dir',dir,'out',out,'lvl',lvl,'look',look)) from public.world_players where seat_id <> s.id and t > now() - interval '20 seconds'), '[]'::json),
    'pts', coalesce((select json_object_agg(ent, round(pts)) from public.world_ents), '{}'::json));
end $$;

grant execute on function public.world_sync(text, jsonb, bigint, jsonb) to anon, authenticated;

select 'ok' as world;
