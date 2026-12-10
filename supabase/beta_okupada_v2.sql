-- Horta Okupada closed beta, update 2: daily play requirement and waiting list.
-- Run once in the Supabase SQL editor, after beta_okupada.sql.
-- Rules:
--   * First 24 hours after taking a seat: at least 5 minutes of play.
--   * Every full day after the day the seat was taken (Europe/Madrid calendar): at least 15 minutes.
--   * A seat offered to someone (top 5, or promoted from the waiting list) must be taken within 48 hours.
--   * A seat that is lost goes to the first person on the waiting list.
--   * Extra seats (Sange, and seats added by the admin) never expire.
-- The rules only start once the game file has been uploaded (the beta is open).

alter table public.beta_seats drop constraint if exists beta_seats_kind_check;
alter table public.beta_seats add constraint beta_seats_kind_check check (kind in ('top','open','extra','lost'));
alter table public.beta_seats add column if not exists offered_at timestamptz;
alter table public.beta_seats add column if not exists first_secs int not null default 0;
alter table public.beta_seats add column if not exists checked_until date;
alter table public.beta_seats add column if not exists last_track timestamptz;
alter table public.beta_seats add column if not exists lost_reason text;
alter table public.beta_seats add column if not exists lost_at timestamptz;

create table if not exists public.beta_play (
  seat_id bigint not null references public.beta_seats(id) on delete cascade,
  day date not null,
  secs int not null default 0,
  primary key (seat_id, day)
);

create table if not exists public.beta_wait (
  id bigserial primary key,
  name text not null,
  created_at timestamptz not null default now()
);
create unique index if not exists beta_wait_name_lower on public.beta_wait (lower(name));

create table if not exists public.beta_meta (
  k text primary key,
  t timestamptz
);

alter table public.beta_play enable row level security;
alter table public.beta_wait enable row level security;
alter table public.beta_meta enable row level security;
revoke all on public.beta_play, public.beta_wait, public.beta_meta from anon, authenticated;

create or replace function public.beta_today()
returns date language sql stable as $$ select (now() at time zone 'Europe/Madrid')::date $$;

-- A seat is lost: it stops counting towards the 20 and its token stops working.
create or replace function public.beta_lose(p_id bigint, p_reason text)
returns void language sql security definer set search_path = public, extensions as $$
  update public.beta_seats set kind = 'lost', token_hash = null, pw_hash = null, lost_reason = p_reason, lost_at = now()
  where id = p_id and kind in ('top','open')
$$;
revoke all on function public.beta_lose(bigint, text) from public, anon, authenticated;

-- Applies the rules and hands free seats to the waiting list. Runs at most every 5 minutes unless forced.
create or replace function public.beta_sweep(p_force boolean default false)
returns void language plpgsql security definer set search_path = public, extensions as $$
declare s record; w record; d date; today date := public.beta_today(); used int; last timestamptz;
begin
  if not exists (select 1 from public.beta_files where path = 'index.html') then return; end if;
  select t into last from public.beta_meta where k = 'sweep';
  if not p_force and last is not null and last > now() - interval '5 minutes' then return; end if;
  perform pg_advisory_xact_lock(4243);
  insert into public.beta_meta(k, t) values ('sweep', now()) on conflict (k) do update set t = now();

  -- 1. Offered but not taken within 48 hours.
  for s in select id from public.beta_seats
           where kind in ('top','open') and claimed_at is null and offered_at is not null and offered_at < now() - interval '48 hours' loop
    perform public.beta_lose(s.id, 'not_taken');
  end loop;

  -- 2. First 24 hours: at least 5 minutes.
  for s in select id from public.beta_seats
           where kind in ('top','open') and claimed_at is not null and claimed_at < now() - interval '24 hours' and first_secs < 300 loop
    perform public.beta_lose(s.id, 'first_day');
  end loop;

  -- 3. Every full day after the day the seat was taken: at least 15 minutes.
  for s in select id, claimed_at, checked_until from public.beta_seats where kind in ('top','open') and claimed_at is not null loop
    d := greatest(coalesce(s.checked_until, (s.claimed_at at time zone 'Europe/Madrid')::date), (s.claimed_at at time zone 'Europe/Madrid')::date) + 1;
    while d < today loop
      if coalesce((select secs from public.beta_play where seat_id = s.id and day = d), 0) < 900 then
        perform public.beta_lose(s.id, 'day ' || to_char(d, 'YYYY-MM-DD'));
        exit;
      end if;
      update public.beta_seats set checked_until = d where id = s.id;
      d := d + 1;
    end loop;
  end loop;

  -- 4. Free seats go to the waiting list, first come first served.
  loop
    select count(*) into used from public.beta_seats where kind in ('top','open');
    exit when used >= 20;
    select * into w from public.beta_wait order by id limit 1;
    exit when not found;
    delete from public.beta_wait where id = w.id;
    update public.beta_seats set kind = 'open', pw_hash = null, token_hash = null, claimed_at = null, offered_at = now(),
      first_secs = 0, checked_until = null, lost_reason = null, lost_at = null
    where lower(name) = lower(w.name) and kind = 'lost';
    if not found then
      insert into public.beta_seats(name, kind, offered_at) values (w.name, 'open', now()) on conflict do nothing;
    end if;
  end loop;
end $$;
revoke all on function public.beta_sweep(boolean) from public, anon, authenticated;

-- Public: state of the beta.
create or replace function public.beta_status()
returns json language plpgsql security definer set search_path = public, extensions as $$
begin
  perform public.beta_sweep();
  return json_build_object(
    'ready', exists (select 1 from public.beta_files where path = 'index.html'),
    'open_total', 15,
    'open_left', least(15, greatest(0, 20 - (select count(*) from public.beta_seats where kind in ('top','open')))),
    'wait', (select count(*) from public.beta_wait),
    'top', coalesce((select json_agg(name order by id) from public.beta_seats where kind = 'top'), '[]'::json),
    'names', coalesce((select json_agg(name order by kind desc, id) from public.beta_seats where kind in ('top','open') and (kind = 'top' or claimed_at is not null)), '[]'::json)
  );
end $$;

create or replace function public.beta_check(p_name text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare s public.beta_seats; n text := trim(coalesce(p_name,'')); pos int;
begin
  perform public.beta_sweep();
  select * into s from public.beta_seats where lower(name) = lower(n) limit 1;
  select count(*) into pos from public.beta_wait where id <= (select id from public.beta_wait where lower(name) = lower(n));
  return json_build_object(
    'seat', case when s.id is null or s.kind = 'lost' then null else s.kind end,
    'claimed', s.claimed_at is not null and s.kind <> 'lost',
    'name', coalesce(s.name, n),
    'lost', s.kind = 'lost',
    'lost_reason', s.lost_reason,
    'offered_until', case when s.kind in ('top','open') and s.claimed_at is null and s.offered_at is not null then s.offered_at + interval '48 hours' end,
    'wait_pos', nullif(pos, 0),
    'wait_total', (select count(*) from public.beta_wait));
end $$;

-- Public: take your seat by choosing a password.
create or replace function public.beta_claim(p_name text, p_pass text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare n text := trim(coalesce(p_name,'')); s public.beta_seats; used int; had boolean;
begin
  if length(n) < 2 or length(n) > 20 then raise exception 'bad_name'; end if;
  if length(coalesce(p_pass,'')) < 6 then raise exception 'short_password'; end if;
  perform public.beta_sweep();
  perform pg_advisory_xact_lock(4242);
  select * into s from public.beta_seats where lower(name) = lower(n);
  had := found;
  if had and s.kind <> 'lost' then
    if s.claimed_at is not null then raise exception 'seat_taken'; end if;
    update public.beta_seats set pw_hash = crypt(p_pass, gen_salt('bf')), claimed_at = now(), first_secs = 0, checked_until = null
    where id = s.id returning * into s;
  else
    select count(*) into used from public.beta_seats where kind in ('top','open');
    if used >= 20 or exists (select 1 from public.beta_wait) then raise exception 'full'; end if;
    if had then
      update public.beta_seats set kind = 'open', pw_hash = crypt(p_pass, gen_salt('bf')), claimed_at = now(), offered_at = null,
        first_secs = 0, checked_until = null, lost_reason = null, lost_at = null
      where id = s.id returning * into s;
    else
      insert into public.beta_seats(name, kind, pw_hash, claimed_at) values (n, 'open', crypt(p_pass, gen_salt('bf')), now()) returning * into s;
    end if;
  end if;
  delete from public.beta_wait where lower(name) = lower(n);
  return json_build_object('token', public.beta_new_token(s.id), 'name', s.name, 'kind', s.kind);
end $$;

create or replace function public.beta_login(p_name text, p_pass text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare s public.beta_seats;
begin
  perform public.beta_sweep();
  select * into s from public.beta_seats where lower(name) = lower(trim(p_name)) and kind <> 'lost' and claimed_at is not null and pw_hash = crypt(coalesce(p_pass,''), pw_hash);
  if not found then raise exception 'bad_login'; end if;
  return json_build_object('token', public.beta_new_token(s.id), 'name', s.name, 'kind', s.kind);
end $$;

create or replace function public.beta_me(p_token text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare s public.beta_seats;
begin
  perform public.beta_sweep();
  s := public.beta_seat_by_token(p_token);
  if s.id is null then return null; end if;
  update public.beta_seats set last_seen = now() where id = s.id;
  return json_build_object('name', s.name, 'kind', s.kind);
end $$;

-- Public: join the waiting list (only when the 20 seats are taken).
create or replace function public.beta_wait_join(p_name text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare n text := trim(coalesce(p_name,'')); pos int;
begin
  if length(n) < 2 or length(n) > 20 then raise exception 'bad_name'; end if;
  perform public.beta_sweep();
  if exists (select 1 from public.beta_seats where lower(name) = lower(n) and kind <> 'lost') then raise exception 'has_seat'; end if;
  if (select count(*) from public.beta_seats where kind in ('top','open')) < 20 and not exists (select 1 from public.beta_wait) then raise exception 'not_full'; end if;
  if (select count(*) from public.beta_wait) >= 500 then raise exception 'too_many'; end if;
  insert into public.beta_wait(name) values (n) on conflict do nothing;
  select count(*) into pos from public.beta_wait where id <= (select id from public.beta_wait where lower(name) = lower(n));
  return json_build_object('pos', pos, 'total', (select count(*) from public.beta_wait));
end $$;

-- Players: what they are doing, plus active seconds of play since the last call.
drop function if exists public.beta_track(text, jsonb, jsonb);
create or replace function public.beta_track(p_token text, p_state jsonb, p_events jsonb, p_secs int default 0)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare s public.beta_seats := public.beta_seat_by_token(p_token); e jsonb; k int := 0; add int; today date := public.beta_today(); tsec int; fsec int;
begin
  if s.id is null then return json_build_object('ok', false); end if;
  add := least(greatest(coalesce(p_secs, 0), 0), 150,
               coalesce(extract(epoch from (now() - s.last_track))::int + 15, 150));
  if add > 0 then
    insert into public.beta_play(seat_id, day, secs) values (s.id, today, add)
    on conflict (seat_id, day) do update set secs = public.beta_play.secs + excluded.secs;
  end if;
  fsec := s.first_secs + case when s.claimed_at > now() - interval '24 hours' then add else 0 end;
  update public.beta_seats set last_track = now(), last_seen = now(), first_secs = fsec where id = s.id;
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
  tsec := coalesce((select secs from public.beta_play where seat_id = s.id and day = today), 0);
  return json_build_object('ok', true, 'kind', s.kind,
    'rule', case when s.kind = 'extra' then null
                 when (s.claimed_at at time zone 'Europe/Madrid')::date = today then 'first'
                 else 'day' end,
    'secs', case when (s.claimed_at at time zone 'Europe/Madrid')::date = today then fsec else tsec end,
    'need', case when (s.claimed_at at time zone 'Europe/Madrid')::date = today then 300 else 900 end);
end $$;

-- Admin: the same data as before plus the waiting list and minutes played per day.
create or replace function public.beta_admin_data(p_pass text, p_days int default 14)
returns json language plpgsql security definer set search_path = public, extensions as $$
begin
  if not public.beta_admin_ok(p_pass) then raise exception 'not_admin'; end if;
  perform public.beta_sweep(true);
  return json_build_object(
    'seats', coalesce((select json_agg(json_build_object('id',id,'name',name,'kind',kind,'claimed',claimed_at,'last_seen',last_seen,'offered',offered_at,'first_secs',first_secs,'lost_reason',lost_reason,'lost_at',lost_at) order by kind desc, id) from public.beta_seats), '[]'::json),
    'states', coalesce((select json_agg(json_build_object('name',name,'state',state,'updated_at',updated_at)) from public.beta_state), '[]'::json),
    'bugs', coalesce((select json_agg(json_build_object('id',id,'name',name,'msg',msg,'ctx',ctx,'has_shot',shot is not null,'status',status,'created_at',created_at) order by created_at desc) from (select * from public.beta_bugs order by created_at desc limit 300) b), '[]'::json),
    'events', coalesce((select json_agg(json_build_object('name',name,'ev',ev,'d',data,'t',created_at)) from (select * from public.beta_events where created_at > now() - make_interval(days => greatest(1, least(p_days, 60))) order by created_at desc limit 8000) x), '[]'::json),
    'files', coalesce((select json_agg(json_build_object('path',path,'size',length(body),'updated_at',updated_at)) from public.beta_files), '[]'::json),
    'wait', coalesce((select json_agg(json_build_object('name',name,'t',created_at) order by id) from public.beta_wait), '[]'::json),
    'play', coalesce((select json_agg(json_build_object('name',b.name,'day',p.day,'secs',p.secs)) from public.beta_play p join public.beta_seats b on b.id = p.seat_id where p.day > public.beta_today() - 14), '[]'::json),
    'today', public.beta_today()
  );
end $$;

-- Uploading the game opens the beta: the 48-hour window for unclaimed seats starts now.
create or replace function public.beta_admin_upload(p_pass text, p_path text, p_mime text, p_body text)
returns boolean language plpgsql security definer set search_path = public, extensions as $$
begin
  if not public.beta_admin_ok(p_pass) then raise exception 'not_admin'; end if;
  if p_path = 'index.html' and not exists (select 1 from public.beta_files where path = 'index.html') then
    -- First upload: the clock starts now for anyone who took a seat before the beta opened.
    update public.beta_seats set claimed_at = now(), first_secs = 0, checked_until = null where kind in ('top','open') and claimed_at is not null;
  end if;
  insert into public.beta_files(path, mime, body, updated_at) values (p_path, coalesce(p_mime,'text/html'), p_body, now())
  on conflict (path) do update set body = excluded.body, mime = excluded.mime, updated_at = now();
  update public.beta_seats set offered_at = now() where kind in ('top','open') and claimed_at is null and offered_at is null;
  return true;
end $$;

-- Admin seat actions, now also: wait_remove (take someone off the waiting list).
create or replace function public.beta_admin_seat(p_pass text, p_action text, p_name text)
returns boolean language plpgsql security definer set search_path = public, extensions as $$
begin
  if not public.beta_admin_ok(p_pass) then raise exception 'not_admin'; end if;
  if p_action = 'add' then
    update public.beta_seats set kind = 'extra', lost_reason = null, lost_at = null, claimed_at = null, pw_hash = null, token_hash = null where lower(name) = lower(trim(p_name)) and kind = 'lost';
    if not found then insert into public.beta_seats(name, kind) values (trim(p_name), 'extra') on conflict do nothing; end if;
    delete from public.beta_wait where lower(name) = lower(trim(p_name));
  elsif p_action = 'remove' then delete from public.beta_seats where lower(name) = lower(trim(p_name));
  elsif p_action = 'reset' then update public.beta_seats set pw_hash = null, token_hash = null, claimed_at = null, offered_at = case when kind in ('top','open') then now() end where lower(name) = lower(trim(p_name)) and kind <> 'lost';
  elsif p_action = 'wait_remove' then delete from public.beta_wait where lower(name) = lower(trim(p_name));
  else raise exception 'bad_action'; end if;
  return true;
end $$;

grant execute on function public.beta_status(), public.beta_check(text), public.beta_claim(text,text), public.beta_login(text,text), public.beta_me(text),
  public.beta_wait_join(text), public.beta_track(text,jsonb,jsonb,int),
  public.beta_admin_data(text,int), public.beta_admin_upload(text,text,text,text), public.beta_admin_seat(text,text,text) to anon, authenticated;

select 'ok' as beta_v2;
