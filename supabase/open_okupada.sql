-- Horta Okupada opens to everyone: no seat limit, no waiting list and no daily play rules.
-- Everybody still gets a personal account (name and password), so the shared world, the online saves and the entity bank keep working.
-- Run once in the Supabase SQL editor, after the other okupada files. Safe to run again.

-- 1. No limit on accounts.
create or replace function public.beta_cap() returns int language sql stable as $$ select 1000000 $$;

-- 2. Nobody loses their account any more for not playing enough.
create or replace function public.beta_sweep(p_force boolean default false)
returns void language plpgsql security definer set search_path = public, extensions as $$
begin
  insert into public.beta_meta(k, t) values ('sweep', now()) on conflict (k) do update set t = now();
end $$;

-- 3. The waiting list is no longer needed.
delete from public.beta_wait;

-- 4. People who lost their seat can come back with the same name: they choose a new password and keep their game.
create or replace function public.beta_check(p_name text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare s public.beta_seats; n text := trim(coalesce(p_name,''));
begin
  select * into s from public.beta_seats where lower(name) = lower(n) limit 1;
  return json_build_object(
    'seat', case when s.id is null or s.kind = 'lost' then null else s.kind end,
    'claimed', s.claimed_at is not null and s.kind <> 'lost' and s.pw_hash is not null,
    'name', coalesce(s.name, n),
    'lost', s.kind = 'lost',
    'lost_reason', null,
    'offered_until', null,
    'wait_pos', null,
    'wait_total', 0);
end $$;

select public.beta_cap() as accounts_limit, (select count(*) from public.beta_wait) as waiting;
