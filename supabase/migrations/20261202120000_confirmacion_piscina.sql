alter table public.bookings
  add column if not exists pool_confirmed_at timestamptz;

-- La confirmación corresponde al horario y a la ficha vigentes.
create or replace function public.clear_pool_confirmation_on_booking_change()
returns trigger language plpgsql set search_path = pg_catalog as $$
begin
  if (old.starts_at, old.status, old.class_type, old.student_id)
    is distinct from (new.starts_at, new.status, new.class_type, new.student_id) then
    new.pool_confirmed_at := null;
  end if;
  return new;
end $$;

drop trigger if exists clear_pool_confirmation_on_booking_change on public.bookings;
create trigger clear_pool_confirmation_on_booking_change
before update of starts_at, status, class_type, student_id on public.bookings
for each row execute function public.clear_pool_confirmation_on_booking_change();

create or replace function public.set_pool_reservation_confirmation(
  p_booking uuid, p_starts timestamptz, p_confirmed boolean
)
returns timestamptz language plpgsql security definer set search_path = public, pg_temp as $$
declare
  account uuid := auth.uid();
  booking public.bookings%rowtype;
  local_day timestamp;
  confirmed_at timestamptz;
begin
  if account is null or p_confirmed is null then raise exception 'Ingresá de nuevo para confirmar la piscina.'; end if;
  perform pg_advisory_xact_lock(hashtext('agenda_emily'), 1);
  select b.* into booking
  from public.bookings b join public.students s on s.id = b.student_id
  where b.id = p_booking and s.account_id = account
  for update of b;
  if not found or booking.status <> 'reservada' or booking.class_type = 'privada'
    or booking.starts_at <= now() or booking.starts_at is distinct from p_starts then
    raise exception 'La sesión cambió o ya empezó. Actualizá Mis clases.';
  end if;

  if p_confirmed then
    local_day := date_trunc('day', booking.starts_at at time zone 'America/Costa_Rica');
    if exists (
      select 1 from public.bookings b join public.students s on s.id = b.student_id
      where s.account_id = account and b.status = 'reservada' and b.class_type <> 'privada'
        and b.pool_confirmed_at is not null and b.starts_at <> booking.starts_at
        and b.starts_at >= (local_day at time zone 'America/Costa_Rica')
        and b.starts_at < ((local_day + interval '1 day') at time zone 'America/Costa_Rica')
    ) then
      raise exception 'Ya confirmaste otro horario de piscina ese día. Revisá tu reserva en la app del condominio antes de cambiar la confirmación.';
    end if;
    confirmed_at := coalesce(booking.pool_confirmed_at, now());
  end if;
  update public.bookings b set pool_confirmed_at = confirmed_at
  from public.students s
  where b.student_id = s.id and s.account_id = account and b.class_type <> 'privada'
    and b.status = 'reservada' and b.starts_at = booking.starts_at;
  return confirmed_at;
end $$;

revoke all on function public.set_pool_reservation_confirmation(uuid,timestamptz,boolean) from public, anon;
grant execute on function public.set_pool_reservation_confirmation(uuid,timestamptz,boolean) to authenticated;
