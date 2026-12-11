-- Horta Okupada: ranking of people (level, flats taken, enemies beaten), read from each player's last game snapshot.
-- Run once in the Supabase SQL editor. Safe to run again.

create or replace function public.world_rank(p_token text, p_by text default 'lvl')
returns json language plpgsql security definer set search_path = public, extensions stable as $$
declare s public.beta_seats := public.beta_seat_by_token(p_token); v_by text := case when p_by in ('lvl','okups','kills') then p_by else 'lvl' end;
begin
  if s.id is null then return json_build_object('ok', false); end if;
  return (
    with p as (
      select st.seat_id, se.name, st.state->>'ent' as ent,
             coalesce((st.state->>'lvl')::int, 1) as lvl, coalesce((st.state->>'xp')::bigint, 0) as xp,
             coalesce((st.state->>'okups')::int, 0) as okups, coalesce((st.state->>'kills')::int, 0) as kills
      from public.beta_state st join public.beta_seats se on se.id = st.seat_id
      where se.kind <> 'lost' and se.claimed_at is not null
    ), r as (
      select p.*, row_number() over (order by
        case v_by when 'okups' then okups when 'kills' then kills else lvl end desc,
        case v_by when 'lvl' then xp else lvl end desc, name) as pos
      from p
    )
    select json_build_object('ok', true, 'by', v_by, 'total', (select count(*) from r),
      'top', coalesce((select json_agg(json_build_object('pos',pos,'name',name,'ent',ent,'lvl',lvl,'okups',okups,'kills',kills) order by pos) from r where pos <= 100), '[]'::json),
      'me', (select json_build_object('pos',pos,'name',name,'ent',ent,'lvl',lvl,'okups',okups,'kills',kills) from r where seat_id = s.id))
  );
end $$;

grant execute on function public.world_rank(text, text) to anon, authenticated;

select 'ok' as rank;
