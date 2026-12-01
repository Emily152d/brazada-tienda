-- Cambia el horario del grupo reservado sin crear registros nuevos.
create or replace function public.admin_move_class(
  p_booking uuid, p_original_starts timestamptz, p_starts timestamptz
)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare
  original public.bookings%rowtype;
  minutes integer;
begin
  if not public.is_profe() then raise exception 'Esta acción es solo para profesora o soporte.'; end if;
  if p_starts is null or not isfinite(p_starts) or p_starts <= now()
      or date_trunc('minute', p_starts) <> p_starts then
    raise exception 'Elegí una fecha y hora futuras.';
  end if;
  if p_original_starts is null or p_original_starts = p_starts then
    raise exception 'Elegí un horario distinto al actual.';
  end if;

  perform pg_advisory_xact_lock(hashtext('agenda_emily'), 1);
  select * into original from public.bookings where id = p_booking for update;
  if not found or original.status <> 'reservada' then
    raise exception 'Esta clase ya cambió. Actualizá la agenda.';
  end if;
  -- Si se perdió la respuesta después de guardar, el reintento devuelve éxito.
  if original.starts_at = p_starts then return; end if;
  if original.starts_at <> p_original_starts or original.starts_at <= now() then
    raise exception 'Esta clase ya cambió o ya empezó. Actualizá la agenda.';
  end if;

  select c.minutos into minutes from public.class_types c where c.id = original.class_type;
  if exists (
    select 1 from public.bookings b join public.class_types c on c.id = b.class_type
    where b.status = 'reservada'
      and not (b.class_type = original.class_type and b.starts_at = original.starts_at)
      and b.starts_at < p_starts + make_interval(mins => minutes)
      and b.starts_at + make_interval(mins => c.minutos) > p_starts
  ) then raise exception 'La nueva hora se cruza con otra clase. Elegí otro horario.'; end if;

  update public.bookings set starts_at = p_starts, updated_at = now()
  where class_type = original.class_type and starts_at = original.starts_at and status = 'reservada';
end $$;

revoke execute on function public.admin_move_class(uuid, timestamptz, timestamptz) from public, anon;
grant execute on function public.admin_move_class(uuid, timestamptz, timestamptz) to authenticated;
