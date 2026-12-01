begin;

create table if not exists public.booking_settings (
  singleton boolean primary key default true check (singleton),
  self_service_open boolean not null default false
);

insert into public.booking_settings (singleton) values (true)
on conflict (singleton) do nothing;

alter table public.booking_settings enable row level security;
revoke all on public.booking_settings from public, anon, authenticated;
grant select on public.booking_settings to anon, authenticated;
drop policy if exists "ver disponibilidad de reservas" on public.booking_settings;
create policy "ver disponibilidad de reservas" on public.booking_settings
  for select to anon, authenticated using (true);

create or replace function public.check_slot(p_class text, p_starts timestamptz) returns void
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare
  local_ts timestamp := p_starts at time zone 'America/Costa_Rica';
begin
  if not coalesce((select self_service_open from public.booking_settings where singleton), false) then
    raise exception 'La agenda está completa. Consultá la disponibilidad con Emily.';
  end if;
  if p_starts <= now() then
    raise exception 'Esa clase ya empezó. Elegí otro horario.';
  end if;
  if p_starts > now() + interval '29 days' then
    raise exception 'Solo se puede reservar en las próximas 4 semanas.';
  end if;
  if not exists (
    select 1 from public.schedule
    where class_type = p_class
      and weekday = extract(dow from local_ts)::int
      and start_time = local_ts::time
  ) then
    raise exception 'Ese horario no existe.';
  end if;
end $$;

commit;
