-- Los alumnos sin cuenta solo se pueden crear desde el panel del personal.
alter table public.students alter column account_id drop not null;

create or replace function public.admin_add_roster_student(p_name text, p_id uuid)
returns uuid language plpgsql security definer set search_path = public, pg_temp as $$
declare
  new_student uuid;
begin
  if not public.is_profe() then raise exception 'Esta acción es solo para profesora o soporte.'; end if;
  if char_length(coalesce(trim(p_name), '')) not between 1 and 100 then
    raise exception 'Escribí un nombre de hasta 100 caracteres.';
  end if;
  insert into public.students (id, name) values (p_id, trim(p_name))
  on conflict (id) do nothing returning id into new_student;
  if new_student is not null then return new_student; end if;
  if exists (select 1 from public.students where id = p_id and name = trim(p_name) and account_id is null) then
    return p_id;
  end if;
  raise exception 'La ficha cambió. Cerrá el formulario y volvé a abrirlo.';
end $$;

create or replace function public.admin_link_roster_student(p_source uuid, p_target uuid)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not public.is_profe() then raise exception 'Esta acción es solo para profesora o soporte.'; end if;
  perform pg_advisory_xact_lock(hashtext('agenda_emily'), 1);
  perform 1 from public.students where id in (p_source, p_target) order by id for update;
  if not exists (select 1 from public.students where id = p_source and account_id is null)
    or not exists (
      select 1 from public.students s join public.profiles p on p.id = s.account_id
      join auth.users u on u.id = p.id
      where s.id = p_target and p.role = 'alumno' and u.email_confirmed_at is not null
    ) then raise exception 'Revisá el alumno interno y la cuenta familiar que seleccionaste.'; end if;
  if exists (
    select 1 from public.bookings a join public.bookings b on a.starts_at = b.starts_at
    where a.student_id = p_source and b.student_id = p_target
      and a.status = 'reservada' and b.status = 'reservada'
  ) then raise exception 'Ya hay una reserva para ambas fichas a la misma hora. Revisá la agenda y quitá la duplicada.'; end if;

  update public.bookings set student_id = p_target, updated_at = now() where student_id = p_source;
  delete from public.students where id = p_source;
end $$;

create or replace function public.admin_roster_link_targets()
returns table(student_id uuid, student_name text, owner_name text, owner_email text)
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  if not public.is_profe() then raise exception 'Esta acción es solo para profesora o soporte.'; end if;
  return query
    select s.id, s.name, p.name, u.email::text
    from public.students s join public.profiles p on p.id = s.account_id
    join auth.users u on u.id = p.id
    where p.role = 'alumno' and u.email_confirmed_at is not null and u.email is not null
    order by u.email, s.name, s.id;
end $$;

revoke execute on function public.admin_add_roster_student(text, uuid),
  public.admin_link_roster_student(uuid, uuid), public.admin_roster_link_targets() from public, anon;
grant execute on function public.admin_add_roster_student(text, uuid),
  public.admin_link_roster_student(uuid, uuid), public.admin_roster_link_targets() to authenticated;

create or replace function public.admin_schedule_class(p_class text, p_starts timestamptz, p_students uuid[])
returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  minutes integer;
begin
  if not public.is_profe() then
    raise exception 'Esta acción es solo para profesora o soporte.';
  end if;
  if coalesce(cardinality(p_students), 0) not between 1 and 3 then
    raise exception 'Elegí de 1 a 3 personas para la clase.';
  end if;
  if p_starts is null or p_starts <= now() or date_trunc('minute', p_starts) <> p_starts then
    raise exception 'Elegí una fecha y hora futuras.';
  end if;
  select minutos into minutes from public.class_types where id = p_class;
  if not found then
    raise exception 'Seleccioná un tipo de clase.';
  end if;
  if (select count(*) from public.students s left join public.profiles p on p.id = s.account_id
      where s.id = any(p_students) and (s.account_id is null or p.role = 'alumno')) <> cardinality(p_students) then
    raise exception 'Seleccioná alumnos de la agenda, sin repetirlos.';
  end if;

  perform pg_advisory_xact_lock(hashtext('agenda_emily'), 1);
  if exists (
    select 1 from public.bookings b join public.class_types c on c.id = b.class_type
    where b.status = 'reservada'
      and b.starts_at < p_starts + make_interval(mins => minutes)
      and b.starts_at + make_interval(mins => c.minutos) > p_starts
  ) then
    raise exception 'Este horario se cruza con otra clase. Elegí otra hora.';
  end if;

  insert into public.bookings (student_id, class_type, starts_at)
  select student, p_class, p_starts from unnest(p_students) as selected(student);
end $$;
