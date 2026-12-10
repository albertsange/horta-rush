-- Horta Okupada closed beta.
-- Run once in the Supabase SQL editor (Project > SQL Editor > New query).
-- BEFORE RUNNING: replace CHANGE-THIS-ADMIN-PASSPHRASE (near the end) with a long passphrase of your own.
-- That passphrase opens the BETA tab of admin.html. Do not share it.

create extension if not exists pgcrypto with schema extensions;

-- Seats: 5 taken from the top of the all-time ranking, 15 open to the first people who claim them.
create table if not exists public.beta_seats (
  id bigserial primary key,
  name text not null,
  kind text not null check (kind in ('top','open','extra')),
  pw_hash text,
  token_hash text,
  claimed_at timestamptz,
  last_seen timestamptz,
  created_at timestamptz not null default now()
);
create unique index if not exists beta_seats_name_lower on public.beta_seats (lower(name));

-- The beta game itself. Only reachable through beta_file() with a valid seat token.
create table if not exists public.beta_files (
  path text primary key,
  mime text not null default 'text/html',
  body text not null,
  updated_at timestamptz not null default now()
);

create table if not exists public.beta_admin (
  id int primary key default 1 check (id = 1),
  pass_hash text not null
);

create table if not exists public.beta_bugs (
  id bigserial primary key,
  seat_id bigint references public.beta_seats(id) on delete set null,
  name text,
  msg text not null,
  ctx jsonb,
  shot text,
  status text not null default 'open' check (status in ('open','done')),
  created_at timestamptz not null default now()
);

create table if not exists public.beta_state (
  seat_id bigint primary key references public.beta_seats(id) on delete cascade,
  name text,
  state jsonb,
  updated_at timestamptz not null default now()
);

create table if not exists public.beta_events (
  id bigserial primary key,
  seat_id bigint references public.beta_seats(id) on delete cascade,
  name text,
  ev text not null,
  data jsonb,
  created_at timestamptz not null default now()
);
create index if not exists beta_events_created on public.beta_events (created_at desc);

-- Nobody reads or writes these tables directly: everything goes through the functions below.
alter table public.beta_seats  enable row level security;
alter table public.beta_files  enable row level security;
alter table public.beta_admin  enable row level security;
alter table public.beta_bugs   enable row level security;
alter table public.beta_state  enable row level security;
alter table public.beta_events enable row level security;
revoke all on public.beta_seats, public.beta_files, public.beta_admin, public.beta_bugs, public.beta_state, public.beta_events from anon, authenticated;

-- Helpers -------------------------------------------------------------------
create or replace function public.beta_seat_by_token(p_token text)
returns public.beta_seats language sql security definer set search_path = public, extensions stable as $$
  select * from public.beta_seats where token_hash = encode(digest(coalesce(p_token,''),'sha256'),'hex') and claimed_at is not null limit 1
$$;
revoke all on function public.beta_seat_by_token(text) from public, anon, authenticated;

create or replace function public.beta_admin_ok(p_pass text)
returns boolean language sql security definer set search_path = public, extensions stable as $$
  select exists(select 1 from public.beta_admin where pass_hash = crypt(coalesce(p_pass,''), pass_hash))
$$;
revoke all on function public.beta_admin_ok(text) from public, anon, authenticated;

create or replace function public.beta_new_token(p_id bigint)
returns text language plpgsql security definer set search_path = public, extensions as $$
declare t text := encode(gen_random_bytes(24),'hex');
begin
  update public.beta_seats set token_hash = encode(digest(t,'sha256'),'hex'), last_seen = now() where id = p_id;
  return t;
end $$;
revoke all on function public.beta_new_token(bigint) from public, anon, authenticated;

-- Public: state of the beta ----------------------------------------------------
create or replace function public.beta_status()
returns json language sql security definer set search_path = public, extensions stable as $$
  select json_build_object(
    'open_total', 15,
    'open_left', greatest(0, 15 - (select count(*) from public.beta_seats where kind = 'open')),
    'top', coalesce((select json_agg(name order by id) from public.beta_seats where kind = 'top'), '[]'::json),
    'names', coalesce((select json_agg(name order by kind desc, id) from public.beta_seats where kind in ('top','open') and (kind = 'top' or claimed_at is not null)), '[]'::json)
  )
$$;

create or replace function public.beta_check(p_name text)
returns json language sql security definer set search_path = public, extensions stable as $$
  select coalesce(
    (select json_build_object('seat', kind, 'claimed', claimed_at is not null, 'name', name) from public.beta_seats where lower(name) = lower(trim(p_name)) limit 1),
    json_build_object('seat', null, 'claimed', false))
$$;

-- Public: take your seat by choosing a password (top-5 seats, or one of the 15 open seats).
create or replace function public.beta_claim(p_name text, p_pass text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare n text := trim(coalesce(p_name,'')); s public.beta_seats; open_used int;
begin
  if length(n) < 2 or length(n) > 20 then raise exception 'bad_name'; end if;
  if length(coalesce(p_pass,'')) < 6 then raise exception 'short_password'; end if;
  perform pg_advisory_xact_lock(4242);
  select * into s from public.beta_seats where lower(name) = lower(n);
  if found then
    if s.claimed_at is not null then raise exception 'seat_taken'; end if;
    update public.beta_seats set pw_hash = crypt(p_pass, gen_salt('bf')), claimed_at = now() where id = s.id;
  else
    select count(*) into open_used from public.beta_seats where kind = 'open';
    if open_used >= 15 then raise exception 'full'; end if;
    insert into public.beta_seats(name, kind, pw_hash, claimed_at) values (n, 'open', crypt(p_pass, gen_salt('bf')), now()) returning * into s;
  end if;
  return json_build_object('token', public.beta_new_token(s.id), 'name', s.name, 'kind', s.kind);
end $$;

create or replace function public.beta_login(p_name text, p_pass text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare s public.beta_seats;
begin
  select * into s from public.beta_seats where lower(name) = lower(trim(p_name)) and claimed_at is not null and pw_hash = crypt(coalesce(p_pass,''), pw_hash);
  if not found then raise exception 'bad_login'; end if;
  return json_build_object('token', public.beta_new_token(s.id), 'name', s.name, 'kind', s.kind);
end $$;

create or replace function public.beta_me(p_token text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare s public.beta_seats := public.beta_seat_by_token(p_token);
begin
  if s.id is null then return null; end if;
  update public.beta_seats set last_seen = now() where id = s.id;
  return json_build_object('name', s.name, 'kind', s.kind);
end $$;

create or replace function public.beta_file(p_token text, p_path text)
returns text language plpgsql security definer set search_path = public, extensions as $$
declare s public.beta_seats := public.beta_seat_by_token(p_token); b text;
begin
  if s.id is null then raise exception 'no_access'; end if;
  select body into b from public.beta_files where path = p_path;
  if b is null then raise exception 'missing_file'; end if;
  update public.beta_seats set last_seen = now() where id = s.id;
  return b;
end $$;

-- Players: report a problem (with optional screenshot), and send what they are doing.
create or replace function public.beta_bug(p_token text, p_msg text, p_ctx jsonb, p_shot text)
returns boolean language plpgsql security definer set search_path = public, extensions as $$
declare s public.beta_seats := public.beta_seat_by_token(p_token);
begin
  if s.id is null then raise exception 'no_access'; end if;
  if length(coalesce(trim(p_msg),'')) < 3 then raise exception 'empty'; end if;
  if (select count(*) from public.beta_bugs where seat_id = s.id and created_at > now() - interval '1 day') >= 40 then raise exception 'too_many'; end if;
  insert into public.beta_bugs(seat_id, name, msg, ctx, shot)
  values (s.id, s.name, left(p_msg, 2000), p_ctx, case when length(coalesce(p_shot,'')) <= 400000 then p_shot end);
  return true;
end $$;

create or replace function public.beta_track(p_token text, p_state jsonb, p_events jsonb)
returns boolean language plpgsql security definer set search_path = public, extensions as $$
declare s public.beta_seats := public.beta_seat_by_token(p_token); e jsonb; k int := 0;
begin
  if s.id is null then return false; end if;
  if p_state is not null and length(p_state::text) < 20000 then
    insert into public.beta_state(seat_id, name, state, updated_at) values (s.id, s.name, p_state, now())
    on conflict (seat_id) do update set state = excluded.state, name = excluded.name, updated_at = now();
  end if;
  if jsonb_typeof(p_events) = 'array' then
    for e in select * from jsonb_array_elements(p_events) loop
      k := k + 1; exit when k > 30;
      insert into public.beta_events(seat_id, name, ev, data) values (s.id, s.name, left(coalesce(e->>'ev','?'), 40), e->'d');
    end loop;
  end if;
  update public.beta_seats set last_seen = now() where id = s.id;
  return true;
end $$;

-- Admin (passphrase) ---------------------------------------------------------------
create or replace function public.beta_admin_data(p_pass text, p_days int default 14)
returns json language plpgsql security definer set search_path = public, extensions as $$
begin
  if not public.beta_admin_ok(p_pass) then raise exception 'not_admin'; end if;
  return json_build_object(
    'seats', coalesce((select json_agg(json_build_object('id',id,'name',name,'kind',kind,'claimed',claimed_at,'last_seen',last_seen) order by kind desc, id) from public.beta_seats), '[]'::json),
    'states', coalesce((select json_agg(json_build_object('name',name,'state',state,'updated_at',updated_at)) from public.beta_state), '[]'::json),
    'bugs', coalesce((select json_agg(json_build_object('id',id,'name',name,'msg',msg,'ctx',ctx,'has_shot',shot is not null,'status',status,'created_at',created_at) order by created_at desc) from (select * from public.beta_bugs order by created_at desc limit 300) b), '[]'::json),
    'events', coalesce((select json_agg(json_build_object('name',name,'ev',ev,'d',data,'t',created_at)) from (select * from public.beta_events where created_at > now() - make_interval(days => greatest(1, least(p_days, 60))) order by created_at desc limit 8000) x), '[]'::json),
    'files', coalesce((select json_agg(json_build_object('path',path,'size',length(body),'updated_at',updated_at)) from public.beta_files), '[]'::json)
  );
end $$;

create or replace function public.beta_admin_shot(p_pass text, p_id bigint)
returns text language plpgsql security definer set search_path = public, extensions as $$
begin
  if not public.beta_admin_ok(p_pass) then raise exception 'not_admin'; end if;
  return (select shot from public.beta_bugs where id = p_id);
end $$;

create or replace function public.beta_admin_bug(p_pass text, p_id bigint, p_status text)
returns boolean language plpgsql security definer set search_path = public, extensions as $$
begin
  if not public.beta_admin_ok(p_pass) then raise exception 'not_admin'; end if;
  update public.beta_bugs set status = p_status where id = p_id;
  return true;
end $$;

create or replace function public.beta_admin_upload(p_pass text, p_path text, p_mime text, p_body text)
returns boolean language plpgsql security definer set search_path = public, extensions as $$
begin
  if not public.beta_admin_ok(p_pass) then raise exception 'not_admin'; end if;
  insert into public.beta_files(path, mime, body, updated_at) values (p_path, coalesce(p_mime,'text/html'), p_body, now())
  on conflict (path) do update set body = excluded.body, mime = excluded.mime, updated_at = now();
  return true;
end $$;

-- add: give someone a seat by name; remove: free a seat; reset: forget the password so they can choose a new one.
create or replace function public.beta_admin_seat(p_pass text, p_action text, p_name text)
returns boolean language plpgsql security definer set search_path = public, extensions as $$
begin
  if not public.beta_admin_ok(p_pass) then raise exception 'not_admin'; end if;
  if p_action = 'add' then insert into public.beta_seats(name, kind) values (trim(p_name), 'extra') on conflict do nothing;
  elsif p_action = 'remove' then delete from public.beta_seats where lower(name) = lower(trim(p_name));
  elsif p_action = 'reset' then update public.beta_seats set pw_hash = null, token_hash = null, claimed_at = null where lower(name) = lower(trim(p_name));
  else raise exception 'bad_action'; end if;
  return true;
end $$;

grant execute on function public.beta_status(), public.beta_check(text), public.beta_claim(text,text), public.beta_login(text,text), public.beta_me(text),
  public.beta_file(text,text), public.beta_bug(text,text,jsonb,text), public.beta_track(text,jsonb,jsonb),
  public.beta_admin_data(text,int), public.beta_admin_shot(text,bigint), public.beta_admin_bug(text,bigint,text),
  public.beta_admin_upload(text,text,text,text), public.beta_admin_seat(text,text,text) to anon, authenticated;

-- Sange (the creator) always has a seat, outside the 20.
insert into public.beta_seats(name, kind) values ('Sange','extra') on conflict do nothing;

-- The 5 names at the top of the all-time ranking right now (Story mode, best score per name).
insert into public.beta_seats(name, kind)
select name, 'top' from (
  select min(trim(name)) as name, max(score) as best from public.scores
  where name is not null and length(trim(name)) >= 2 and lower(trim(name)) <> 'sange'
    and (fighter is null or (fighter not like 'S|%' and fighter not like 'Z|%' and fighter not like 'D|%'))
  group by lower(trim(name)) order by best desc limit 5
) t
on conflict do nothing;

-- Admin passphrase for the BETA tab of admin.html. Replace the text before running.
insert into public.beta_admin(id, pass_hash) values (1, crypt('CHANGE-THIS-ADMIN-PASSPHRASE', gen_salt('bf')))
on conflict (id) do update set pass_hash = excluded.pass_hash;

-- Check: which 5 names got the top seats.
select name, kind from public.beta_seats order by id;
