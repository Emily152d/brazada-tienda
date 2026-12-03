begin;

-- Toda alta o movimiento usa la misma agenda y los mismos criterios de ocupación.
create or replace function public.agenda_slot_available(
  p_class text, p_starts timestamptz, p_students uuid[], p_ignore uuid[], p_join boolean
) returns boolean
language sql stable set search_path = public, pg_temp as $$
  select cardinality(p_students) between 1 and target.cupo
    and count(occupying.id) + cardinality(p_students) <= target.cupo
    and not coalesce(bool_or(
      not p_join or occupying.class_type <> p_class or occupying.starts_at <> p_starts
      or occupying.student_id = any(p_students)
    ) filter (where occupying.id is not null), false)
  from public.class_types target
  left join lateral (
    select b.id, b.class_type, b.starts_at, b.student_id
    from public.bookings b join public.class_types c on c.id = b.class_type
    where b.status in ('reservada', 'asistió', 'ausente') and not (b.id = any(p_ignore))
      and b.starts_at < p_starts + make_interval(mins => target.minutos)
      and b.starts_at + make_interval(mins => c.minutos) > p_starts
  ) occupying on true
  where target.id = p_class
  group by target.cupo;
$$;
revoke all on function public.agenda_slot_available(text,timestamptz,uuid[],uuid[],boolean)
  from public, anon, authenticated;

create or replace function public.book_class(p_student uuid, p_class text, p_starts timestamptz)
returns public.bookings
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  b public.bookings;
begin
  perform pg_advisory_xact_lock(hashtext('agenda_emily'), 1);
  p_starts := date_trunc('minute', p_starts);
  perform 1 from public.students where id = p_student and account_id = auth.uid() for share;
  if not found then
    raise exception 'No se encontró el alumno en tu cuenta.';
  end if;
  perform public.check_slot(p_class, p_starts);
  if not coalesce(public.agenda_slot_available(p_class, p_starts, array[p_student], '{}'::uuid[], true), false) then
    raise exception 'La clase está llena o se cruza con otra reserva.';
  end if;
  insert into public.bookings (student_id, class_type, starts_at)
  values (p_student, p_class, p_starts)
  returning * into b;
  return b;
end $$;

create or replace function public.reschedule_booking(p_booking uuid, p_starts timestamptz)
returns public.bookings
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  b public.bookings;
begin
  perform pg_advisory_xact_lock(hashtext('agenda_emily'), 1);
  p_starts := date_trunc('minute', p_starts);
  select bk.* into b from public.bookings bk
  join public.students s on s.id = bk.student_id
  where bk.id = p_booking and s.account_id = auth.uid() and bk.status = 'reservada'
  for update of bk;
  if not found then
    raise exception 'No se encontró la reserva.';
  end if;
  if b.starts_at - now() < interval '12 hours' then
    raise exception 'Faltan menos de 12 horas para la clase. Escribile a la profe por WhatsApp.';
  end if;
  if p_starts - now() < interval '12 hours' then
    raise exception 'El nuevo horario debe ser al menos 12 horas después de ahora.';
  end if;
  perform public.check_slot(b.class_type, p_starts);
  if not coalesce(public.agenda_slot_available(b.class_type, p_starts, array[b.student_id], array[b.id], true), false) then
    raise exception 'La clase está llena o se cruza con otra reserva.';
  end if;
  update public.bookings set starts_at = p_starts, updated_at = now()
  where id = b.id returning * into b;
  return b;
end $$;

create or replace function public.check_slot(p_class text, p_starts timestamptz) returns void
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare
  local_ts timestamp := p_starts at time zone 'America/Costa_Rica';
begin
  if not coalesce((select self_service_open from public.booking_settings where singleton), false) then
    raise exception 'La agenda está completa. Consultá la disponibilidad con Emily.';
  end if;
  if p_starts is null or not isfinite(p_starts) or p_starts <= now() then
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

create or replace function public.slot_counts(p_from timestamptz, p_to timestamptz)
returns table (class_type text, starts_at timestamptz, taken int)
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  if p_from is null or p_to is null or not isfinite(p_from) or not isfinite(p_to)
      or p_to <= p_from or p_to - p_from > interval '35 days' then
    raise exception 'El rango de fechas no es válido.';
  end if;
  if not exists (select 1 from public.booking_settings where singleton and self_service_open) then return; end if;
  return query
    select b.class_type, b.starts_at, count(*)::int
    from public.bookings b
    where b.status = 'reservada' and b.starts_at >= p_from and b.starts_at < p_to
      and b.starts_at > now() and b.starts_at <= now() + interval '29 days'
      and exists (
        select 1 from public.schedule s
        where s.class_type = b.class_type
          and s.weekday = extract(dow from b.starts_at at time zone 'America/Costa_Rica')
          and s.start_time = (b.starts_at at time zone 'America/Costa_Rica')::time
      )
    group by b.class_type, b.starts_at;
end $$;

create or replace function public.admin_plan_class_series(
  p_class text, p_starts timestamptz, p_students uuid[], p_offsets integer[], p_save boolean
)
returns table (week_offset integer, starts_at timestamptz, available boolean)
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  capacity integer;
  candidates timestamptz[];
  free_slots timestamptz[];
begin
  if not public.is_profe() then raise exception 'Esta acción es solo para profesora o soporte.'; end if;
  if coalesce(cardinality(p_students), 0) not between 1 and 3 then
    raise exception 'Elegí de 1 a 3 personas para la clase.';
  end if;
  if p_starts is null or not isfinite(p_starts) or p_starts <= now() or date_trunc('minute', p_starts) <> p_starts then
    raise exception 'Elegí una fecha y hora futuras.';
  end if;
  if coalesce(cardinality(p_offsets), 0) not between 1 and 12 or exists (
    select 1 from unnest(p_offsets) as chosen(n) where n is null or n not between 0 and 11
  ) or (select count(distinct n) from unnest(p_offsets) as chosen(n)) <> cardinality(p_offsets) then
    raise exception 'Elegí hasta 12 semanas distintas.';
  end if;

  perform pg_advisory_xact_lock(hashtext('agenda_emily'), 1);
  select cupo into capacity from public.class_types where id = p_class;
  if not found then raise exception 'Seleccioná un tipo de clase.'; end if;

  if cardinality(p_students) > capacity then
    raise exception 'La cantidad de alumnos supera el cupo de esa clase.';
  end if;
  if (select count(*) from public.students s left join public.profiles p on p.id = s.account_id
      where s.id = any(p_students) and (s.account_id is null or p.role = 'alumno')) <> cardinality(p_students) then
    raise exception 'Seleccioná alumnos de la agenda, sin repetirlos.';
  end if;

  select array_agg(
    ((p_starts at time zone 'America/Costa_Rica') + make_interval(days => 7 * n)) at time zone 'America/Costa_Rica'
    order by ordinal
  ) into candidates
  from unnest(p_offsets) with ordinality as chosen(n, ordinal);

  select coalesce(array_agg(candidate), '{}'::timestamptz[]) into free_slots
  from unnest(candidates) as slots(candidate)
  where public.agenda_slot_available(p_class, candidate, p_students, '{}'::uuid[], false);

  if p_save then
    if cardinality(free_slots) <> cardinality(candidates) then
      raise exception 'Un horario se cruza con otra clase. Revisá las fechas otra vez.';
    end if;
    insert into public.bookings (student_id, class_type, starts_at)
    select student, p_class, candidate
    from unnest(p_students) as roster(student) cross join unnest(candidates) as slots(candidate);
  end if;

  return query select chosen.n, slots.candidate, slots.candidate = any(free_slots)
  from unnest(p_offsets) with ordinality as chosen(n, ordinal)
  join unnest(candidates) with ordinality as slots(candidate, ordinal) using (ordinal)
  order by chosen.n;
end $$;

create or replace function public.admin_move_class(
  p_booking uuid, p_original_starts timestamptz, p_starts timestamptz
)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare
  original public.bookings%rowtype;
  group_ids uuid[];
  group_students uuid[];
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

  select array_agg(b.id), array_agg(b.student_id) into group_ids, group_students
  from public.bookings b
  where b.class_type = original.class_type and b.starts_at = original.starts_at and b.status = 'reservada';
  if not public.agenda_slot_available(original.class_type, p_starts, group_students, group_ids, false) then
    raise exception 'La nueva hora se cruza con otra clase o el grupo supera el cupo.';
  end if;

  update public.bookings set starts_at = p_starts, updated_at = now()
  where class_type = original.class_type and starts_at = original.starts_at and status = 'reservada';
end $$;

commit;
