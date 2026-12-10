-- Horta Okupada beta: 25 seats (5 from the ranking + 20 open). Change the number in beta_cap() to resize again.

create or replace function public.beta_cap() returns int language sql immutable as $$ select 25 $$;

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
    exit when used >= public.beta_cap();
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

create or replace function public.beta_status()
returns json language plpgsql security definer set search_path = public, extensions as $$
begin
  perform public.beta_sweep();
  return json_build_object(
    'ready', exists (select 1 from public.beta_files where path = 'index.html'),
    'open_total', public.beta_cap() - 5,
    'open_left', least(public.beta_cap() - 5, greatest(0, public.beta_cap() - (select count(*) from public.beta_seats where kind in ('top','open')))),
    'wait', (select count(*) from public.beta_wait),
    'top', coalesce((select json_agg(name order by id) from public.beta_seats where kind = 'top'), '[]'::json),
    'names', coalesce((select json_agg(name order by kind desc, id) from public.beta_seats where kind in ('top','open') and (kind = 'top' or claimed_at is not null)), '[]'::json)
  );
end $$;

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
    if used >= public.beta_cap() or exists (select 1 from public.beta_wait) then raise exception 'full'; end if;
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

create or replace function public.beta_wait_join(p_name text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare n text := trim(coalesce(p_name,'')); pos int;
begin
  if length(n) < 2 or length(n) > 20 then raise exception 'bad_name'; end if;
  perform public.beta_sweep();
  if exists (select 1 from public.beta_seats where lower(name) = lower(n) and kind <> 'lost') then raise exception 'has_seat'; end if;
  if (select count(*) from public.beta_seats where kind in ('top','open')) < public.beta_cap() and not exists (select 1 from public.beta_wait) then raise exception 'not_full'; end if;
  if (select count(*) from public.beta_wait) >= 500 then raise exception 'too_many'; end if;
  insert into public.beta_wait(name) values (n) on conflict do nothing;
  select count(*) into pos from public.beta_wait where id <= (select id from public.beta_wait where lower(name) = lower(n));
  return json_build_object('pos', pos, 'total', (select count(*) from public.beta_wait));
end $$;

select public.beta_cap() as seats, public.beta_status()->>'open_left' as open_left;
