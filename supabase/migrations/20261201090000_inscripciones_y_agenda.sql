begin;

alter table public.profiles
  add column if not exists package_id integer references public.packages(id),
  add column if not exists enrollment_date date;

create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  m jsonb := coalesce(new.raw_user_meta_data, '{}'::jsonb);
begin
  insert into public.profiles (id, name, email, phone)
  values (new.id,
          coalesce(nullif(trim(m->>'name'), ''), nullif(split_part(coalesce(new.email, ''), '@', 1), ''), 'Alumno'),
          coalesce(new.email, ''),
          coalesce(m->>'phone', ''))
  on conflict (id) do nothing;
  if nullif(trim(m->>'student_name'), '') is not null then
    insert into public.students (account_id, name, age, is_self)
    values (new.id, trim(m->>'student_name'), coalesce(m->>'student_age', ''),
            coalesce(m->>'is_self', 'false') = 'true');
  end if;
  return new;
end $$;

create or replace function public.ensure_enrollment_payment(p_account uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  today date := public.cr_today();
  first_of_month date := date_trunc('month', today)::date;
  enrollment date;
  price integer;
begin
  select p.enrollment_date, k.precio into enrollment, price
  from public.profiles p join public.packages k on k.id = p.package_id
  where p.id = p_account and p.role = 'alumno';
  if not found or enrollment is null or enrollment > today then
    return;
  end if;

  insert into public.payments (account_id, year, month, amount, due_date)
  select p_account, extract(year from due)::integer, extract(month from due)::integer, price, due
  from (values (first_of_month + 4), ((first_of_month + interval '1 month')::date + 4)) dates(due)
  where (due = first_of_month + 4 and (today <= due or enrollment < first_of_month))
     or (due <> first_of_month + 4 and today > first_of_month + 4)
  on conflict (account_id, year, month) do nothing;
end $$;

create or replace function public.ensure_my_payment() returns void
language sql security definer set search_path = public, pg_temp as $$
  select public.ensure_enrollment_payment(auth.uid());
$$;

create or replace function public.admin_confirm_enrollment(p_account uuid, p_package integer) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not public.is_profe() then
    raise exception 'Esta acción es solo para profesora o soporte.';
  end if;
  perform 1 from public.packages where id = p_package and activo;
  if not found then
    raise exception 'Seleccioná un paquete activo.';
  end if;
  update public.profiles
  set package_id = p_package, enrollment_date = coalesce(enrollment_date, public.cr_today())
  where id = p_account and role = 'alumno';
  if not found then
    raise exception 'No se encontró la cuenta de la familia.';
  end if;
  perform public.ensure_enrollment_payment(p_account);
end $$;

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
  if (select count(*) from public.students s join public.profiles p on p.id = s.account_id
      where s.id = any(p_students) and p.role = 'alumno') <> cardinality(p_students) then
    raise exception 'Seleccioná alumnos de cuentas activas, sin repetirlos.';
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

revoke execute on function public.ensure_enrollment_payment(uuid) from public, anon, authenticated;
revoke execute on function public.ensure_my_payment(), public.admin_confirm_enrollment(uuid, integer),
  public.admin_schedule_class(text, timestamptz, uuid[]) from public, anon;
grant execute on function public.ensure_my_payment(), public.admin_confirm_enrollment(uuid, integer),
  public.admin_schedule_class(text, timestamptz, uuid[]) to authenticated;

commit;
