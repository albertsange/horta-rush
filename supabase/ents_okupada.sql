-- Horta Okupada beta: what belongs to a whole entity is shared by all its members.
-- The common fund, the materials, the local upgrades, the bank (objects, pieces and money), the local garden and the roster.
-- Run once in the Supabase SQL editor, after world_okupada.sql. Safe to run again.

create table if not exists public.world_entstate (
  ent text primary key,
  data jsonb not null default '{"fund":0,"mats":{},"up":{},"items":{},"gear":[],"money":0,"hort":[],"roster":{}}'::jsonb,
  rev bigint not null default 0,
  updated_at timestamptz not null default now()
);
alter table public.world_entstate enable row level security;
revoke all on public.world_entstate from anon, authenticated;

-- Changes go up as small operations, so two members playing at once never overwrite each other.
-- Taking something out only works if it is still there; the answer says which operations were refused.
create or replace function public.ent_sync(p_token text, p_ent text, p_ops jsonb)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare s public.beta_seats := public.beta_seat_by_token(p_token);
  ents text[] := array['xango','reducte','horteres','queixal','sanfran','castell','diables','arraner'];
  d jsonb; o jsonb; k text; i text; n bigint; cur bigint; res jsonb := '[]'::jsonb; okk boolean; nops int := 0; g jsonb; idx int;
begin
  if s.id is null then return json_build_object('ok', false, 'why', 'seat'); end if;
  if p_ent is null or not (p_ent = any(ents)) then return json_build_object('ok', false, 'why', 'ent'); end if;
  insert into public.world_entstate(ent) values (p_ent) on conflict (ent) do nothing;
  select data into d from public.world_entstate where ent = p_ent for update;
  if jsonb_typeof(p_ops) = 'array' then
    for o in select * from jsonb_array_elements(p_ops) loop
      nops := nops + 1; exit when nops > 200;
      k := o->>'k'; i := left(coalesce(o->>'i', ''), 40); okk := true;
      if k in ('fund', 'money') then
        n := coalesce((o->>'n')::bigint, 0); cur := coalesce((d->>k)::bigint, 0);
        if cur + n < 0 then okk := false; else d := jsonb_set(d, array[k], to_jsonb(cur + n)); end if;
      elsif k in ('mat', 'item') then
        n := coalesce((o->>'n')::bigint, 0);
        k := case when k = 'mat' then 'mats' else 'items' end;
        cur := coalesce((d->k->>i)::bigint, 0);
        if i = '' or cur + n < 0 then okk := false;
        elsif cur + n = 0 then d := jsonb_set(d, array[k], coalesce(d->k, '{}'::jsonb) - i);
        else d := jsonb_set(d, array[k], coalesce(d->k, '{}'::jsonb) || jsonb_build_object(i, cur + n)); end if;
      elsif k = 'up' then
        n := least(10, greatest(0, coalesce((o->>'n')::bigint, 0)));
        if n > coalesce((d->'up'->>i)::bigint, 0) then d := jsonb_set(d, '{up}', coalesce(d->'up', '{}'::jsonb) || jsonb_build_object(i, n)); end if;
      elsif k = 'gadd' then
        g := o->'g';
        if jsonb_typeof(g) <> 'object' or length(g::text) > 600 or jsonb_array_length(coalesce(d->'gear', '[]'::jsonb)) >= 400 then okk := false;
        else d := jsonb_set(d, '{gear}', coalesce(d->'gear', '[]'::jsonb) || jsonb_build_array(g)); end if;
      elsif k = 'gtake' then
        idx := null;
        select ord - 1 into idx from jsonb_array_elements(coalesce(d->'gear', '[]'::jsonb)) with ordinality as t(v, ord) where v->>'uid' = o->>'uid' limit 1;
        if idx is null then okk := false; else d := jsonb_set(d, '{gear}', (d->'gear') - idx); end if;
      elsif k = 'hort' then
        idx := coalesce((o->>'n')::int, -1);
        if idx < 0 or idx > 11 or jsonb_typeof(o->'s') <> 'object' then okk := false;
        else
          while jsonb_array_length(coalesce(d->'hort', '[]'::jsonb)) <= idx loop d := jsonb_set(d, '{hort}', coalesce(d->'hort', '[]'::jsonb) || '[{"c":null,"ready":0}]'::jsonb); end loop;
          d := jsonb_set(d, array['hort', idx::text], o->'s');
        end if;
      elsif k = 'roster' then
        if i = '' or length(coalesce(o->'v', 'null'::jsonb)::text) > 300 then okk := false;
        else d := jsonb_set(d, '{roster}', coalesce(d->'roster', '{}'::jsonb) || jsonb_build_object(i, o->'v')); end if;
      else okk := false;
      end if;
      res := res || to_jsonb(okk);
    end loop;
  end if;
  update public.world_entstate set data = d, rev = rev + case when nops > 0 then 1 else 0 end, updated_at = now() where ent = p_ent;
  return json_build_object('ok', true, 'res', res, 'state', d, 'rev', (select rev from public.world_entstate where ent = p_ent));
end $$;

grant execute on function public.ent_sync(text, text, jsonb) to anon, authenticated;

select 'ok' as ents;
