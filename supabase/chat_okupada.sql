-- Horta Okupada beta chat. Run once in the Supabase SQL editor. Safe to run again.
create table if not exists public.world_chat (
  id bigserial primary key,
  seat_id bigint references public.beta_seats(id) on delete set null,
  name text, ent text, msg text not null,
  t timestamptz not null default now()
);
alter table public.world_chat enable row level security;
revoke all on public.world_chat from anon, authenticated;

create or replace function public.world_chat(p_token text, p_since bigint, p_msg text, p_ent text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare s public.beta_seats := public.beta_seat_by_token(p_token); m text := left(trim(coalesce(p_msg,'')), 140);
begin
  if s.id is null then return json_build_object('ok', false); end if;
  if length(m) > 0 then
    if exists (select 1 from public.world_chat where seat_id = s.id and t > now() - interval '2 seconds') then raise exception 'slow'; end if;
    insert into public.world_chat(seat_id, name, ent, msg) values (s.id, s.name, left(p_ent, 20), m);
    if random() < .02 then delete from public.world_chat where t < now() - interval '3 days'; end if;
  end if;
  return json_build_object('ok', true, 'msgs', coalesce((select json_agg(json_build_object('id',id,'name',name,'ent',ent,'msg',msg,'t',t) order by id) from (
    select * from public.world_chat where id > coalesce(p_since, 0) order by id desc limit 40) x), '[]'::json));
end $$;
grant execute on function public.world_chat(text, bigint, text, text) to anon, authenticated;
select 'ok' as chat;
