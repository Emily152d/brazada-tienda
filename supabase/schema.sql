-- Brazada: clases, reservas y pagos.
-- Pegar completo en Supabase > SQL Editor > Run. Se puede volver a ejecutar sin perder datos.
-- Horas en America/Costa_Rica. Las reglas de negocio se validan aquí, no solo en la página.

create extension if not exists pgcrypto;

-- Catálogo -------------------------------------------------------------------

create table if not exists public.class_types (
  id text primary key,
  nombre text not null,
  edades text not null,
  minutos int not null,
  cupo int not null check (cupo > 0),
  orden int not null default 0
);

create table if not exists public.schedule (
  id bigint generated always as identity primary key,
  weekday int not null check (weekday between 0 and 6), -- 0 = domingo, igual que Date.getDay()
  start_time time not null,
  class_type text not null references public.class_types(id) on delete cascade,
  unique (weekday, start_time, class_type)
);

create table if not exists public.plans (
  name text primary key,
  price int not null check (price >= 0),
  monthly boolean not null
);

-- Cuentas, alumnos, reservas y pagos ----------------------------------------

create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  name text not null,
  email text not null,
  phone text not null default '',
  plan text references public.plans(name) on update cascade,
  role text not null default 'alumno',
  created_at timestamptz not null default now()
);

alter table public.profiles
  drop constraint if exists profiles_role_check,
  add constraint profiles_role_check check (role in ('alumno', 'profe', 'soporte'));

create table if not exists public.students (
  id uuid primary key default gen_random_uuid(),
  account_id uuid not null references public.profiles(id) on delete cascade,
  name text not null check (length(trim(name)) > 0),
  age text not null default '',
  is_self boolean not null default false,
  created_at timestamptz not null default now()
);

create table if not exists public.bookings (
  id uuid primary key default gen_random_uuid(),
  student_id uuid not null references public.students(id) on delete cascade,
  class_type text not null references public.class_types(id),
  starts_at timestamptz not null,
  status text not null default 'reservada' check (status in ('reservada', 'cancelada', 'asistió')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create unique index if not exists bookings_one_per_student_slot
  on public.bookings (student_id, starts_at) where status = 'reservada';
create index if not exists bookings_by_slot
  on public.bookings (class_type, starts_at) where status = 'reservada';

-- month va de 1 a 12. "Vencido" no se guarda: es un pago pendiente cuya due_date ya pasó.
create table if not exists public.payments (
  id uuid primary key default gen_random_uuid(),
  account_id uuid not null references public.profiles(id) on delete cascade,
  year int not null,
  month int not null check (month between 1 and 12),
  amount int not null check (amount >= 0),
  due_date date not null,
  paid_date date,
  status text not null default 'pendiente' check (status in ('pendiente', 'en revisión', 'pagado')),
  created_at timestamptz not null default now(),
  unique (account_id, year, month)
);

-- Datos iniciales (ejemplos: Emily los ajusta aquí) --------------------------

insert into public.class_types (id, nombre, edades, minutos, cupo, orden) values
  ('ninos-inicio',     'Niños principiantes',          '4 a 7 años',          45, 6, 1),
  ('ninos-intermedio', 'Niños nivel intermedio',       '8 a 12 años',         45, 8, 2),
  ('adultos-inicio',   'Adultos principiantes',        'Adultos',             60, 6, 3),
  ('adultos-tecnica',  'Técnica y acondicionamiento',  'Adultos',             60, 8, 4),
  ('privada',          'Clase privada',                'Todas las edades',    45, 1, 5)
on conflict (id) do nothing;
update public.class_types set nombre = 'Clase privada a domicilio', edades = 'Bebés, niños, adultos y adultos mayores' where id = 'privada';

insert into public.schedule (weekday, start_time, class_type) values
  (1, '16:00', 'ninos-inicio'), (1, '17:00', 'ninos-intermedio'), (1, '18:30', 'adultos-inicio'),
  (3, '16:00', 'ninos-inicio'), (3, '17:00', 'ninos-intermedio'), (3, '18:30', 'adultos-inicio'),
  (2, '06:00', 'adultos-tecnica'), (2, '16:00', 'ninos-inicio'), (2, '17:00', 'ninos-intermedio'),
  (4, '06:00', 'adultos-tecnica'), (4, '16:00', 'ninos-inicio'), (4, '17:00', 'ninos-intermedio'),
  (5, '15:00', 'privada'), (5, '16:00', 'privada'), (5, '17:00', 'privada'),
  (6, '08:00', 'ninos-inicio'), (6, '09:00', 'ninos-intermedio'), (6, '10:00', 'adultos-inicio')
on conflict (weekday, start_time, class_type) do nothing;

insert into public.plans (name, price, monthly) values
  ('1 clase por semana', 28000, true),
  ('2 clases por semana', 48000, true),
  ('Clase suelta', 9000, false),
  ('Clase privada', 15000, false)
on conflict (name) do nothing;

-- Funciones de apoyo ---------------------------------------------------------

-- Las políticas y funciones existentes usan este nombre para el acceso al panel.
create or replace function public.is_profe() returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (
    select 1 from public.profiles where id = auth.uid() and role in ('profe', 'soporte')
  );
$$;

create or replace function public.cr_today() returns date
language sql stable set search_path = pg_catalog, public as $$
  select (now() at time zone 'America/Costa_Rica')::date;
$$;

-- Crea el perfil y el primer alumno a partir de los datos del registro.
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

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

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

-- Comprueba que la hora pedida existe en el horario y está dentro de la ventana de reservas.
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

-- Cupos ocupados por clase, sin revelar quién reservó. Visible para todos.
create or replace function public.slot_counts(p_from timestamptz, p_to timestamptz)
returns table (class_type text, starts_at timestamptz, taken int)
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  if p_to <= p_from or p_to - p_from > interval '35 days' then
    raise exception 'El rango de fechas no es válido.';
  end if;
  return query
    select b.class_type, b.starts_at, count(*)::int
    from public.bookings b
    where b.status = 'reservada' and b.starts_at >= p_from and b.starts_at < p_to
    group by b.class_type, b.starts_at;
end $$;

-- Acciones del alumno --------------------------------------------------------

create or replace function public.book_class(p_student uuid, p_class text, p_starts timestamptz)
returns public.bookings
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  b public.bookings;
  cap int;
begin
  p_starts := date_trunc('minute', p_starts);
  perform 1 from public.students where id = p_student and account_id = auth.uid() for share;
  if not found then
    raise exception 'No se encontró el alumno en tu cuenta.';
  end if;
  perform public.check_slot(p_class, p_starts);
  perform pg_advisory_xact_lock(hashtext(p_class || ':' || extract(epoch from p_starts)::text));
  if exists (select 1 from public.bookings
             where student_id = p_student and starts_at = p_starts and status = 'reservada') then
    raise exception 'Este alumno ya tiene una reserva en ese horario.';
  end if;
  select cupo into cap from public.class_types where id = p_class;
  if cap is null then
    raise exception 'Tipo de clase no válido.';
  end if;
  if (select count(*) from public.bookings
      where class_type = p_class and starts_at = p_starts and status = 'reservada') >= cap then
    raise exception 'La clase ya está llena.';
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
  cap int;
begin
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
  perform pg_advisory_xact_lock(hashtext(b.class_type || ':' || extract(epoch from p_starts)::text));
  if exists (select 1 from public.bookings
             where student_id = b.student_id and starts_at = p_starts
               and status = 'reservada' and id <> b.id) then
    raise exception 'Este alumno ya tiene una reserva en ese horario.';
  end if;
  select cupo into cap from public.class_types where id = b.class_type;
  if (select count(*) from public.bookings
      where class_type = b.class_type and starts_at = p_starts
        and status = 'reservada' and id <> b.id) >= cap then
    raise exception 'La clase ya está llena.';
  end if;
  update public.bookings set starts_at = p_starts, updated_at = now()
  where id = b.id returning * into b;
  return b;
end $$;

create or replace function public.cancel_booking(p_booking uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  b public.bookings;
begin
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
  update public.bookings set status = 'cancelada', updated_at = now() where id = b.id;
end $$;

create or replace function public.remove_student(p_student uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform 1 from public.students where id = p_student and account_id = auth.uid() for update;
  if not found then
    raise exception 'No se encontró el alumno.';
  end if;
  if exists (select 1 from public.bookings
             where student_id = p_student and status = 'reservada' and starts_at > now()) then
    raise exception 'Primero cancelá las clases futuras de este alumno.';
  end if;
  delete from public.students where id = p_student;
end $$;

-- Crea el cobro del próximo mes para planes mensuales (vence el día 5). La página lo llama al iniciar sesión.
create or replace function public.report_payment(p_payment uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  update public.payments set status = 'en revisión'
  where id = p_payment and account_id = auth.uid() and status = 'pendiente';
  if not found then
    raise exception 'No se puede reportar este pago.';
  end if;
end $$;

-- Acciones de la profe -------------------------------------------------------

create or replace function public.confirm_payment(p_payment uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not public.is_profe() then
    raise exception 'Esta acción es solo para la profe.';
  end if;
  update public.payments set status = 'pagado', paid_date = public.cr_today()
  where id = p_payment and status <> 'pagado';
  if not found then
    raise exception 'No se encontró el pago o ya estaba confirmado.';
  end if;
end $$;

create or replace function public.admin_cancel_booking(p_booking uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not public.is_profe() then
    raise exception 'Esta acción es solo para la profe.';
  end if;
  update public.bookings set status = 'cancelada', updated_at = now()
  where id = p_booking and status = 'reservada';
  if not found then
    raise exception 'No se encontró la reserva.';
  end if;
end $$;

-- Asistencia: la profe marca si la persona vino ('asistió'), no vino ('ausente') o lo deshace ('reservada').
alter table public.bookings drop constraint if exists bookings_status_check;
alter table public.bookings add constraint bookings_status_check
  check (status in ('reservada', 'cancelada', 'asistió', 'ausente'));

create or replace function public.mark_attendance(p_booking uuid, p_status text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not public.is_profe() then
    raise exception 'Esta acción es solo para la profe.';
  end if;
  if p_status not in ('asistió', 'ausente', 'reservada') then
    raise exception 'Estado de asistencia no válido.';
  end if;
  update public.bookings set status = p_status, updated_at = now()
  where id = p_booking and status in ('reservada', 'asistió', 'ausente') and starts_at <= now();
  if not found then
    raise exception 'Solo se puede marcar asistencia de una clase que ya empezó.';
  end if;
end $$;

-- Permisos de funciones ------------------------------------------------------

revoke execute on function
  public.handle_new_user(), public.check_slot(text, timestamptz),
  public.book_class(uuid, text, timestamptz), public.reschedule_booking(uuid, timestamptz),
  public.cancel_booking(uuid), public.remove_student(uuid),
  public.report_payment(uuid), public.confirm_payment(uuid), public.admin_cancel_booking(uuid),
  public.mark_attendance(uuid, text)
  from public, anon;
revoke execute on function public.handle_new_user(), public.check_slot(text, timestamptz) from authenticated;
grant execute on function public.handle_new_user() to supabase_auth_admin;
grant execute on function
  public.book_class(uuid, text, timestamptz), public.reschedule_booking(uuid, timestamptz),
  public.cancel_booking(uuid), public.remove_student(uuid),
  public.report_payment(uuid), public.confirm_payment(uuid), public.admin_cancel_booking(uuid),
  public.mark_attendance(uuid, text)
  to authenticated;
grant execute on function public.slot_counts(timestamptz, timestamptz), public.is_profe(), public.cr_today()
  to anon, authenticated;

-- Seguridad por filas (RLS) --------------------------------------------------

alter table public.class_types enable row level security;
alter table public.schedule    enable row level security;
alter table public.plans       enable row level security;
alter table public.profiles    enable row level security;
alter table public.students    enable row level security;
alter table public.bookings    enable row level security;
alter table public.payments    enable row level security;

drop policy if exists "catalogo publico" on public.class_types;
create policy "catalogo publico" on public.class_types for select to anon, authenticated using (true);
drop policy if exists "horario publico" on public.schedule;
create policy "horario publico" on public.schedule for select to anon, authenticated using (true);
drop policy if exists "planes publicos" on public.plans;
create policy "planes publicos" on public.plans for select to anon, authenticated using (true);

drop policy if exists "ver perfil" on public.profiles;
create policy "ver perfil" on public.profiles for select to authenticated
  using (id = auth.uid() or public.is_profe());
drop policy if exists "editar mi perfil" on public.profiles;
create policy "editar mi perfil" on public.profiles for update to authenticated
  using (id = auth.uid()) with check (id = auth.uid());

drop policy if exists "ver alumnos" on public.students;
create policy "ver alumnos" on public.students for select to authenticated
  using (account_id = auth.uid() or public.is_profe());
drop policy if exists "agregar alumno" on public.students;
create policy "agregar alumno" on public.students for insert to authenticated
  with check (account_id = auth.uid());
drop policy if exists "editar alumno" on public.students;
create policy "editar alumno" on public.students for update to authenticated
  using (account_id = auth.uid()) with check (account_id = auth.uid());

drop policy if exists "ver reservas" on public.bookings;
create policy "ver reservas" on public.bookings for select to authenticated
  using (public.is_profe()
         or exists (select 1 from public.students s where s.id = student_id and s.account_id = auth.uid()));

drop policy if exists "ver pagos" on public.payments;
create policy "ver pagos" on public.payments for select to authenticated
  using (account_id = auth.uid() or public.is_profe());

-- Las tablas solo se modifican con las funciones de arriba, salvo estos casos:
revoke insert, update, delete on public.class_types, public.schedule, public.plans,
  public.bookings, public.payments from anon, authenticated;
revoke insert, update, delete on public.profiles, public.students from anon;
revoke update (name, email, phone, plan, role) on public.profiles from authenticated;
revoke insert, update, delete on public.profiles from authenticated;
grant update (name, phone) on public.profiles to authenticated; -- el plan lo cambia la profe
revoke update (name, age, is_self, account_id) on public.students from authenticated;
revoke update, delete on public.students from authenticated;
grant update (name, age) on public.students to authenticated;

-- Productos de la tienda --------------------------------------------------------
-- Todos ven los productos activos; solo la profe crea, edita u oculta productos (panel > Productos).
create table if not exists public.products (
  id text primary key check (id ~ '^[a-z0-9-]+$'),
  cat text not null check (cat in ('gafas', 'gorras', 'entrenamiento', 'trajes', 'accesorios')),
  nombre text not null check (length(trim(nombre)) > 0),
  precio int not null check (precio >= 0),
  para text not null default 'Todos' check (para in ('Niños', 'Adultos', 'Todos')),
  corto text not null default '',
  descripcion text not null default '',
  profe text,
  colores text[] not null default array['Celeste']::text[] check (cardinality(colores) > 0),
  tallas text[],
  talla_nombre text not null default 'Talla',
  dibujo text not null default 'kit',
  tag text check (tag in ('recomendado', 'nuevo', 'ultimas')),
  detalles text[] not null default '{}'::text[],
  agotado boolean not null default false,
  activo boolean not null default true,
  orden int not null default 100,
  updated_at timestamptz not null default now()
);

alter table public.products enable row level security;
drop policy if exists "ver productos" on public.products;
create policy "ver productos" on public.products for select to anon, authenticated
  using (activo or public.is_profe());
drop policy if exists "profe crea productos" on public.products;
create policy "profe crea productos" on public.products for insert to authenticated
  with check (public.is_profe());
drop policy if exists "profe edita productos" on public.products;
create policy "profe edita productos" on public.products for update to authenticated
  using (public.is_profe()) with check (public.is_profe());
revoke insert, update, delete on public.products from anon;
revoke delete on public.products from authenticated;

insert into public.products (id, cat, nombre, precio, para, corto, descripcion, profe, colores, tallas, talla_nombre, dibujo, tag, detalles, orden) values
  ('gafas-junior', 'gafas', 'Gafas Junior Antiempañante', 6500, 'Niños', 'Ajuste cómodo para tus primeras brazadas.', 'Gafas para niños de 6 a 12 años, con ajuste suave y lentes antiempañantes para ver con claridad durante la clase.', 'Son las que uso con mis alumnos de 6 a 12 años: ajustan sin apretar y no se empañan.', array['Lila', 'Celeste', 'Rosa']::text[], null, 'Edad', 'gafas', 'recomendado', array['Recomendadas para edades de 6 a 12 años.', 'Puente y correa ajustables para un sello cómodo.', 'Lentes antiempañantes para piscina.']::text[], 1),
  ('gafas-entreno', 'gafas', 'Gafas de Entrenamiento', 9900, 'Adultos', 'Lente claro para piscina techada.', 'Gafas cómodas para entrenamiento frecuente en piscina techada. Su lente claro ayuda a mantener una visión natural bajo techo.', null, array['Negro', 'Celeste', 'Transparente']::text[], null, 'Talla', 'gafas', null, array['Lente claro para piscinas techadas.', 'Correa ajustable para un calce firme.', 'Diseñadas para sesiones frecuentes.']::text[], 2),
  ('gafas-espejo', 'gafas', 'Gafas Espejadas Pro', 14900, 'Adultos', 'Protección UV para nadar al aire libre.', 'Gafas con lente espejado para entrenar al aire libre. La protección UV ayuda a cuidar tus ojos cuando nadás bajo el sol.', null, array['Plateado', 'Azul', 'Lila']::text[], null, 'Talla', 'gafas', 'nuevo', array['Lente espejado para reducir el brillo.', 'Protección UV para piscina al aire libre.', 'Correa ajustable de buen soporte.']::text[], 3),
  ('gorra-silicona', 'gorras', 'Gorra de Silicona', 5500, 'Todos', 'Ayuda a proteger el pelo del cloro.', 'Gorra flexible de silicona para cubrir el cabello y ayudar a reducir el contacto con el cloro. Disponible en tallas para niño y adulto.', 'Dura más que la de tela y protege mejor el pelo del cloro.', array['Lila', 'Celeste', 'Negro', 'Blanco']::text[], array['Niño', 'Adulto']::text[], 'Talla', 'gorra', 'recomendado', array['Material flexible de silicona.', 'Disponible en talla de niño y adulto.', 'Se enjuaga con facilidad después de la clase.']::text[], 4),
  ('gorra-lycra', 'gorras', 'Gorra de Lycra', 3900, 'Niños', 'Cómoda para los más pequeños; no jala el pelo.', 'Gorra suave de lycra, cómoda para los más pequeños y fácil de poner. No jala el pelo al retirarla.', null, array['Celeste', 'Rosa', 'Amarillo']::text[], array['Niño', 'Adulto']::text[], 'Talla', 'gorra', null, array['Tela suave que no jala el pelo.', 'Fácil de poner y quitar.', 'Disponible en talla de niño y adulto.']::text[], 5),
  ('tabla', 'entrenamiento', 'Tabla de Nado', 8500, 'Todos', 'Practique la patada con buen apoyo.', 'Tabla de nado liviana que brinda apoyo para practicar la patada y mejorar la posición de las piernas. La Junior es para menores de 10 años.', 'La base para aprender a patear bien. La Junior es para menores de 10 años.', array['Celeste', 'Lila', 'Amarillo']::text[], array['Junior', 'Adulto']::text[], 'Tamaño', 'tabla', 'recomendado', array['Ayuda a trabajar la patada por separado.', 'Tamaño Junior recomendado para menores de 10 años.', 'Espuma liviana fácil de sujetar.']::text[], 6),
  ('pull-buoy', 'entrenamiento', 'Pull Buoy', 7500, 'Adultos', 'Aísle las piernas y practique la brazada.', 'Flotador para colocar entre las piernas y concentrarse en la técnica de brazos y la posición del cuerpo.', null, array['Lila', 'Celeste']::text[], null, 'Talla', 'pullbuoy', null, array['Diseñado para entrenar la brazada.', 'Se coloca entre los muslos.', 'Liviano y fácil de llevar.']::text[], 7),
  ('manoplas', 'entrenamiento', 'Manoplas de Entrenamiento', 8900, 'Adultos', 'Sienta mejor el agarre del agua.', 'Manoplas para trabajar el agarre y la fuerza de la brazada. Elegí una talla cómoda para tu mano.', null, array['Celeste', 'Lila', 'Negro']::text[], array['S', 'M', 'L']::text[], 'Talla', 'manoplas', null, array['Para practicar el agarre del agua.', 'Correa ajustable para sujetarlas a la mano.', 'Tallas S, M y L.']::text[], 8),
  ('aletas', 'entrenamiento', 'Aletas Cortas de Silicona', 18500, 'Todos', 'Impulso y control para tus entrenamientos.', 'Aletas cortas de silicona para trabajar la patada con control en piscina. Seleccioná tu talla de pie.', null, array['Celeste', 'Lila', 'Amarillo']::text[], array['32-33', '34-35', '36-37', '38-39', '40-41', '42-43']::text[], 'Talla de pie', 'aletas', 'ultimas', array['Diseño corto para entrenamientos en piscina.', 'Silicona flexible y cómoda.', 'Elegí la talla según tu número de calzado.']::text[], 9),
  ('traje-dama', 'trajes', 'Traje Enterizo Dama', 24900, 'Adultos', 'Tela resistente al cloro para entrenar.', 'Traje enterizo de natación con tela resistente al cloro y calce pensado para acompañar tus entrenamientos.', null, array['Negro/Lila', 'Azul/Celeste', 'Coral/Negro']::text[], array['XS', 'S', 'M', 'L', 'XL']::text[], 'Talla', 'traje', 'recomendado', array['Tela resistente al cloro.', 'Diseño enterizo para nadar con comodidad.', 'Cambio de talla sujeto a condiciones de higiene.']::text[], 10),
  ('jammer', 'trajes', 'Jammer Caballero', 19900, 'Adultos', 'Calce firme para tus sesiones de piscina.', 'Jammer de natación de largo a la rodilla, pensado para un calce firme y cómodo durante el entrenamiento.', null, array['Negro/Celeste', 'Azul/Lila']::text[], array['28', '30', '32', '34', '36']::text[], 'Talla', 'jammer', null, array['Largo a la rodilla para entrenar.', 'Cintura elástica con cordón ajustable.', 'Tallas numéricas del 28 al 36.']::text[], 11),
  ('traje-nina', 'trajes', 'Traje de Baño Niña', 15900, 'Niños', 'Enterizo con protección UV 50+.', 'Traje de baño enterizo para niña con protección UV 50+, listo para clases y juegos en el agua.', null, array['Lila/Celeste', 'Rosa/Lila', 'Turquesa/Amarillo']::text[], array['4', '6', '8', '10', '12', '14']::text[], 'Talla', 'trajenina', null, array['Protección UV 50+.', 'Diseño enterizo cómodo para nadar.', 'Tallas infantiles del 4 al 14.']::text[], 12),
  ('boxer-nino', 'trajes', 'Bóxer de Natación Niño', 12900, 'Niños', 'Bóxer cómodo para la clase de natación.', 'Bóxer de natación para niño con cintura ajustable y calce cómodo para moverse con libertad en la piscina.', null, array['Celeste/Negro', 'Azul/Amarillo', 'Lila/Negro']::text[], array['4', '6', '8', '10', '12', '14']::text[], 'Talla', 'boxer', null, array['Cintura elástica con ajuste.', 'Diseño cómodo para clases de natación.', 'Tallas infantiles del 4 al 14.']::text[], 13),
  ('tapones', 'accesorios', 'Tapones de Silicona', 2500, 'Todos', 'Incluye estuche para guardarlos.', 'Tapones de silicona reutilizables para ayudar a evitar que entre agua en los oídos. Incluye estuche.', null, array['Celeste', 'Lila', 'Amarillo']::text[], null, 'Talla', 'tapones', null, array['Silicona suave y reutilizable.', 'Incluye estuche de guardado.', 'Enjuagalos y dejalos secar después de usarlos.']::text[], 14),
  ('toalla', 'accesorios', 'Toalla de Microfibra', 9500, 'Todos', 'Secado rápido, 70 x 140 cm.', 'Toalla de microfibra liviana y compacta, de secado rápido. Medida: 70 x 140 cm.', null, array['Lila', 'Celeste', 'Turquesa']::text[], null, 'Talla', 'toalla', null, array['Medida de 70 x 140 cm.', 'Secado rápido después de nadar.', 'Liviana para llevar a clase.']::text[], 15),
  ('bolso', 'accesorios', 'Bolso de Malla', 7900, 'Todos', 'Llevá tu equipo mojado con ventilación.', 'Bolso de malla para transportar el equipo de natación mojado y dejar que circule el aire.', null, array['Negro', 'Lila', 'Celeste']::text[], null, 'Talla', 'bolso', null, array['Malla ventilada para guardar equipo mojado.', 'Cordón ajustable para cerrar.', 'Cómodo para llevar a tus clases.']::text[], 16),
  ('kit', 'accesorios', 'Kit Primera Clase', 12900, 'Todos', 'Gafas Junior, gorra de silicona y tapones.', 'Todo lo esencial para empezar: gafas Junior, gorra de silicona y tapones. Por separado cuesta ₡14.500, así que con el kit ahorra ₡1.600.', 'Es lo que pido para la primera clase. Con esto ya podés empezar.', array['Lila', 'Celeste', 'Rosa']::text[], array['Niño', 'Adulto']::text[], 'Talla de gorra', 'kit', 'recomendado', array['Incluye gafas Junior, gorra de silicona y tapones.', 'El kit cuesta ₡12.900; por separado suma ₡14.500.', 'Una opción práctica para tu primera clase.']::text[], 17)
on conflict (id) do nothing;

-- Paquetes mensuales (fuente de verdad del recomendador) --------------------------

create table if not exists public.packages (
  id serial primary key,
  clases int not null check (clases > 0),
  personas int not null check (personas between 1 and 3),
  precio int not null check (precio >= 0),
  activo boolean not null default true,
  unique (clases, personas)
);
grant select on public.packages to anon, authenticated;
grant all on public.packages to service_role;
grant usage, select on sequence public.packages_id_seq to service_role;
alter table public.packages enable row level security;
drop policy if exists "paquetes publicos" on public.packages;
create policy "paquetes publicos" on public.packages for select to anon, authenticated using (activo);
drop policy if exists "profe edita paquetes" on public.packages;
create policy "profe edita paquetes" on public.packages for all to authenticated
  using (public.is_profe()) with check (public.is_profe());
grant insert, update, delete on public.packages to authenticated;
grant usage, select on sequence public.packages_id_seq to authenticated;

insert into public.packages (clases, personas, precio) values
  (4,1,37000),(4,2,58000),(4,3,75000),
  (8,1,72000),(8,2,110000),(8,3,145000),
  (12,1,98000),(12,2,145000),(12,3,190000)
on conflict (clases, personas) do nothing;

-- Solicitudes del recomendador de paquetes (solo las ve la profe) ------------------

create table if not exists public.recommendation_requests (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  nombre text, contacto text,
  objetivos text not null, experiencia text not null, disponibilidad text not null,
  para_quien text, personas int,
  paquete_clases int, paquete_personas int, paquete_precio int, tipo_clase text, razon text
);
grant all on public.recommendation_requests to service_role;
grant select, delete on public.recommendation_requests to authenticated;
alter table public.recommendation_requests enable row level security;
drop policy if exists "profe ve solicitudes" on public.recommendation_requests;
create policy "profe ve solicitudes" on public.recommendation_requests for select to authenticated using (public.is_profe());
drop policy if exists "profe borra solicitudes" on public.recommendation_requests;
create policy "profe borra solicitudes" on public.recommendation_requests for delete to authenticated using (public.is_profe());

-- Mensajes de la página de contacto (cualquiera envía, solo la profe lee) -----------

create table if not exists public.contact_messages (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  nombre text not null check (char_length(nombre) between 1 and 100),
  telefono text check (char_length(telefono) <= 30),
  correo text check (char_length(correo) <= 255),
  motivo text check (char_length(motivo) <= 60),
  mensaje text not null check (char_length(mensaje) between 1 and 1500),
  leido boolean not null default false
);
grant insert on public.contact_messages to anon, authenticated;
grant select, update, delete on public.contact_messages to authenticated;
grant all on public.contact_messages to service_role;
alter table public.contact_messages enable row level security;
drop policy if exists "enviar mensaje" on public.contact_messages;
create policy "enviar mensaje" on public.contact_messages for insert to anon, authenticated with check (leido = false);
drop policy if exists "profe lee mensajes" on public.contact_messages;
create policy "profe lee mensajes" on public.contact_messages for select to authenticated using (public.is_profe());
drop policy if exists "profe marca mensajes" on public.contact_messages;
create policy "profe marca mensajes" on public.contact_messages for update to authenticated using (public.is_profe()) with check (public.is_profe());
drop policy if exists "profe borra mensajes" on public.contact_messages;
create policy "profe borra mensajes" on public.contact_messages for delete to authenticated using (public.is_profe());

-- Inscripciones, mensualidades y agenda interna -------------------------------

alter table public.profiles
  add column if not exists package_id integer references public.packages(id),
  add column if not exists enrollment_date date;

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
-- El personal ve pedidos y actualiza su estado. La tienda registra el pedido por RPC.
create table if not exists public.store_orders (
  id uuid primary key,
  number text not null unique,
  created_at timestamptz not null default now(),
  customer_name text not null check (char_length(customer_name) between 1 and 100),
  phone text not null check (phone ~ '^[0-9]{8}$'),
  delivery text not null check (delivery in ('clase', 'gam', 'correos')),
  address text check (char_length(address) <= 400),
  notes text check (char_length(notes) <= 400),
  items jsonb not null,
  subtotal bigint not null,
  total bigint not null,
  status text not null default 'recibido'
    check (status in ('recibido', 'confirmado', 'pagado', 'entregado', 'cancelado'))
);
alter table public.store_orders enable row level security;
revoke all on public.store_orders from anon, authenticated;
grant select, update(status) on public.store_orders to authenticated;
grant all on public.store_orders to service_role;
drop policy if exists "personal lee pedidos" on public.store_orders;
create policy "personal lee pedidos" on public.store_orders for select to authenticated using (public.is_profe());
drop policy if exists "personal actualiza pedidos" on public.store_orders;
create policy "personal actualiza pedidos" on public.store_orders for update to authenticated
  using (public.is_profe()) with check (public.is_profe());

create or replace function public.submit_store_order(
  p_id uuid, p_name text, p_phone text, p_delivery text, p_address text, p_notes text, p_items jsonb
) returns table(order_number text, order_total bigint)
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  item jsonb;
  product public.products%rowtype;
  quantity integer;
  new_items jsonb := '[]';
  items_total bigint := 0;
  delivery_cost integer;
begin
  if p_id is null or nullif(trim(p_name), '') is null or char_length(p_name) > 100
    or p_phone is null or p_phone !~ '^[0-9]{8}$'
    or coalesce(char_length(p_address), 0) > 400 or coalesce(char_length(p_notes), 0) > 400 then
    raise exception 'Revisá el nombre, el teléfono y los datos de entrega.';
  end if;
  delivery_cost := case p_delivery when 'clase' then 0 when 'gam' then 3000 when 'correos' then 2800 end;
  if delivery_cost is null or (delivery_cost > 0 and nullif(trim(p_address), '') is null) then
    raise exception 'Revisá la opción y la dirección de entrega.';
  end if;
  if jsonb_typeof(p_items) is distinct from 'array' then
    raise exception 'Revisá los artículos de tu carrito.';
  end if;
  if jsonb_array_length(p_items) not between 1 and 40 then
    raise exception 'El pedido debe incluir entre 1 y 40 líneas.';
  end if;
  perform pg_advisory_xact_lock(hashtextextended(p_id::text, 0));
  return query select o.number, o.total from public.store_orders o where o.id = p_id and o.phone = p_phone and o.customer_name = trim(p_name);
  if found then return; end if;
  for item in select value from jsonb_array_elements(p_items) loop
    if coalesce(item->>'qty', '') !~ '^([1-9]|[1-9][0-9])$' then
      raise exception 'Revisá las cantidades del carrito.';
    end if;
    quantity := (item->>'qty')::integer;
    select * into product from public.products where id = item->>'id' and activo and not agotado;
    if not found or not coalesce(item->>'color' = any(product.colores), false)
      or (coalesce(cardinality(product.tallas), 0) > 0
        and not coalesce(item->>'size' = any(product.tallas), false))
      or (coalesce(cardinality(product.tallas), 0) = 0 and coalesce(item->>'size', '') <> '')
      or item->>'price' is distinct from product.precio::text then
      raise exception 'Cambió el precio o la disponibilidad de un artículo. Revisá tu carrito.';
    end if;
    new_items := new_items || jsonb_build_array(jsonb_build_object(
      'name', product.nombre, 'qty', quantity, 'color', item->>'color',
      'size', item->>'size', 'price', product.precio));
    items_total := items_total + product.precio::bigint * quantity;
  end loop;
  return query insert into public.store_orders as o
    (id, number, customer_name, phone, delivery, address, notes, items, subtotal, total)
    values (p_id, 'BRZ-' || upper(left(replace(p_id::text, '-', ''), 12)), trim(p_name), p_phone, p_delivery,
      case when delivery_cost > 0 then trim(p_address) end, nullif(trim(p_notes), ''),
      new_items, items_total, items_total + delivery_cost)
    returning o.number, o.total;
end $$;

revoke all on function public.submit_store_order(uuid, text, text, text, text, text, jsonb) from public;
grant execute on function public.submit_store_order(uuid, text, text, text, text, text, jsonb) to anon, authenticated;

-- El servidor asigna el identificador, el estado y la fecha de cada mensaje.
revoke insert on public.contact_messages from anon, authenticated;
grant insert(nombre, telefono, correo, motivo, mensaje) on public.contact_messages to anon, authenticated;

-- Las notificaciones se envían desde una tarea privada. El correo lleva solo el enlace al panel.
create table if not exists public.contact_notification_cursor (
  singleton boolean primary key default true check (singleton),
  through_at timestamptz not null default now(),
  pending_through_at timestamptz
);
insert into public.contact_notification_cursor default values on conflict do nothing;
alter table public.contact_notification_cursor enable row level security;
revoke all on public.contact_notification_cursor from anon, authenticated;
grant select, update on public.contact_notification_cursor to service_role;

alter table public.bookings add column if not exists rain_group uuid;
create index if not exists bookings_pending_rain on public.bookings (starts_at) where status = 'por reprogramar';

alter table public.bookings drop constraint if exists bookings_status_check;
alter table public.bookings add constraint bookings_status_check
  check (status in ('reservada', 'cancelada', 'asistió', 'ausente', 'por reprogramar'));

create or replace function public.admin_rain_reschedule(p_booking uuid, p_starts timestamptz default null)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare
  original public.bookings%rowtype;
  students uuid[];
begin
  if not public.is_profe() then
    raise exception 'Esta acción es solo para profesora o soporte.';
  end if;
  perform pg_advisory_xact_lock(hashtext('agenda_emily'), 1);
  select * into original from public.bookings where id = p_booking for update;
  if not found then raise exception 'No se encontró la clase.'; end if;

  if p_starts is null then
    if original.status <> 'reservada' then raise exception 'La clase ya cambió de estado.'; end if;
    update public.bookings set status = 'por reprogramar', rain_group = original.id, updated_at = now()
    where class_type = original.class_type and starts_at = original.starts_at and status = 'reservada';
  else
    if original.status <> 'por reprogramar' then raise exception 'La clase ya cambió de estado.'; end if;
    select array_agg(student_id) into students from public.bookings
    where rain_group = original.rain_group and status = 'por reprogramar';
    perform public.admin_schedule_class(original.class_type, p_starts, students);
    update public.bookings set status = 'cancelada', updated_at = now()
    where rain_group = original.rain_group and status = 'por reprogramar';
  end if;
end $$;

revoke all on function public.admin_rain_reschedule(uuid, timestamptz) from public, anon;
grant execute on function public.admin_rain_reschedule(uuid, timestamptz) to authenticated;

-- Las familias conservan la opción de cancelar una clase pendiente de fecha.
create or replace function public.cancel_booking(p_booking uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  b public.bookings;
begin
  perform pg_advisory_xact_lock(hashtext('agenda_emily'), 1);
  select bk.* into b from public.bookings bk
  join public.students s on s.id = bk.student_id
  where bk.id = p_booking and s.account_id = auth.uid() and bk.status in ('reservada', 'por reprogramar')
  for update of bk;
  if not found then
    raise exception 'No se encontró la reserva.';
  end if;
  if b.status = 'reservada' and b.starts_at - now() < interval '12 hours' then
    raise exception 'Faltan menos de 12 horas para la clase. Escribile a la profe por WhatsApp.';
  end if;
  update public.bookings set status = 'cancelada', updated_at = now() where id = b.id;
end $$;

create or replace function public.remove_student(p_student uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform 1 from public.students where id = p_student and account_id = auth.uid() for update;
  if not found then
    raise exception 'No se encontró el alumno.';
  end if;
  if exists (select 1 from public.bookings
             where student_id = p_student
               and (status = 'por reprogramar' or (status = 'reservada' and starts_at > now()))) then
    raise exception 'Primero cancelá las clases futuras o por reprogramar de este alumno.';
  end if;
  delete from public.students where id = p_student;
end $$;
alter table public.payments
  add column if not exists receipt_slot uuid not null default gen_random_uuid(),
  add column if not exists receipt_submitted_at timestamptz,
  add column if not exists receipt_review_note text;

-- Una ruta privada por mensualidad y revisión. La corrección cambia la ruta
-- autorizada, de modo que un comprobante ya revisado no se pueda sobrescribir.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('comprobantes-pago', 'comprobantes-pago', false, 2097152,
  array['image/jpeg', 'image/png', 'application/pdf'])
on conflict (id) do update set public = excluded.public,
  file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;

-- https://supabase.com/docs/guides/storage/security/access-control
drop policy if exists "familia adjunta comprobante" on storage.objects;
create policy "familia adjunta comprobante" on storage.objects for insert to authenticated
  with check (bucket_id = 'comprobantes-pago' and exists (
    select 1 from public.payments p
    where p.account_id = (select auth.uid()) and p.status = 'pendiente'
      and name = p.account_id::text || '/' || p.id::text || '/' || p.receipt_slot::text
  ));

drop policy if exists "familia y personal leen comprobantes" on storage.objects;
create policy "familia y personal leen comprobantes" on storage.objects for select to authenticated
  using (bucket_id = 'comprobantes-pago' and exists (
    select 1 from public.payments p
    where (p.account_id = (select auth.uid()) or (select public.is_profe()))
      and name = p.account_id::text || '/' || p.id::text || '/' || p.receipt_slot::text
  ));

create or replace function public.submit_payment_receipt(p_payment uuid, p_slot uuid)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare
  payment public.payments%rowtype;
begin
  select * into payment from public.payments
  where id = p_payment and account_id = auth.uid() and receipt_slot = p_slot for update;
  if not found then raise exception 'El pago cambió. Actualizá la página e intentá de nuevo.'; end if;
  if payment.status = 'en revisión' and payment.receipt_submitted_at is not null then return; end if;
  if payment.status <> 'pendiente' then raise exception 'Este pago ya cambió de estado.'; end if;

  if not exists (
    select 1 from storage.objects o where o.bucket_id = 'comprobantes-pago'
      and o.name = payment.account_id::text || '/' || payment.id::text || '/' || p_slot::text
  ) then raise exception 'Falta adjuntar el comprobante.'; end if;

  update public.payments
  set status = 'en revisión', receipt_submitted_at = now(), receipt_review_note = null
  where id = p_payment;
end $$;

create or replace function public.request_payment_receipt_replacement(p_payment uuid, p_slot uuid, p_note text)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not public.is_profe() then raise exception 'Esta acción es solo para profesora o soporte.'; end if;
  if char_length(coalesce(trim(p_note), '')) not between 1 and 300 then
    raise exception 'Escribí el motivo de la solicitud (máximo 300 caracteres).';
  end if;
  update public.payments
  set status = 'pendiente', receipt_submitted_at = null, receipt_slot = gen_random_uuid(),
      receipt_review_note = trim(p_note)
  where id = p_payment and status = 'en revisión' and receipt_submitted_at is not null
    and receipt_slot = p_slot;
  if not found then raise exception 'El pago cambió. Actualizá el panel.'; end if;
end $$;

revoke execute on function public.submit_payment_receipt(uuid, uuid),
  public.request_payment_receipt_replacement(uuid, uuid, text) from public, anon;
grant execute on function public.submit_payment_receipt(uuid, uuid),
  public.request_payment_receipt_replacement(uuid, uuid, text) to authenticated;

create or replace function public.confirm_payment_receipt(p_payment uuid, p_slot uuid)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not public.is_profe() then raise exception 'Esta acción es solo para profesora o soporte.'; end if;
  perform 1 from public.payments where id = p_payment and receipt_slot = p_slot for update;
  if not found then raise exception 'El pago cambió. Actualizá el panel.'; end if;
  perform public.confirm_payment(p_payment);
end $$;

revoke execute on function public.confirm_payment_receipt(uuid, uuid) from public, anon;
grant execute on function public.confirm_payment_receipt(uuid, uuid) to authenticated;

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
create table if not exists public.weekly_class_summaries (
  week_start date primary key,
  scheduled_classes integer not null,
  pending_classes integer not null,
  prepared_at timestamptz not null default now(),
  sent_at timestamptz
);

alter table public.weekly_class_summaries enable row level security;
revoke all on public.weekly_class_summaries from anon, authenticated;
grant select, update(sent_at) on public.weekly_class_summaries to service_role;

-- Guarda un único conteo por semana antes de llamar a Resend. Los reintentos
-- conservan el contenido y quedan dentro de la ventana de idempotencia de Resend.
create or replace function public.prepare_weekly_class_summary(p_current timestamptz default now())
returns table (week_start date, scheduled_classes integer, pending_classes integer)
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  local_day date := timezone('America/Costa_Rica', p_current)::date;
  monday date := date_trunc('week', local_day::timestamp)::date;
begin
  if local_day <> monday then return; end if;

  insert into public.weekly_class_summaries as w (week_start, scheduled_classes, pending_classes, prepared_at)
  select monday,
    (select count(distinct (b.class_type, b.starts_at))::int from public.bookings b
      where b.status = 'reservada'
        and b.starts_at >= (monday::timestamp at time zone 'America/Costa_Rica')
        and b.starts_at < ((monday + 7)::timestamp at time zone 'America/Costa_Rica')),
    (select count(distinct b.rain_group)::int from public.bookings b where b.status = 'por reprogramar'),
    p_current
  on conflict on constraint weekly_class_summaries_pkey do nothing;

  return query
    select w.week_start, w.scheduled_classes, w.pending_classes
    from public.weekly_class_summaries w
    where w.week_start = monday and w.sent_at is null
      and w.prepared_at > p_current - interval '23 hours'
      and (w.scheduled_classes > 0 or w.pending_classes > 0);
end $$;

revoke execute on function public.prepare_weekly_class_summary(timestamptz) from public, anon, authenticated;
grant execute on function public.prepare_weekly_class_summary(timestamptz) to service_role;

-- Hasta que Emily confirme el catálogo, la tienda admite consultas del catálogo.
create table if not exists public.store_settings (
  singleton boolean primary key default true check (singleton),
  orders_open boolean not null default false
);
insert into public.store_settings default values on conflict (singleton) do nothing;
alter table public.store_settings enable row level security;
revoke all on public.store_settings from public, anon, authenticated;
grant select on public.store_settings to anon, authenticated;
drop policy if exists "ver estado de la tienda" on public.store_settings;
create policy "ver estado de la tienda" on public.store_settings for select to anon, authenticated using (true);

create or replace function public.admin_set_store_orders_open(p_open boolean)
returns boolean language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not public.is_profe() then raise exception 'Esta acción es solo para profesora o soporte.'; end if;
  if p_open is null then raise exception 'Elegí si querés abrir o pausar los pedidos.'; end if;
  update public.store_settings set orders_open = p_open where singleton;
  if not found then raise exception 'No se pudo consultar el estado de la tienda.'; end if;
  return p_open;
end $$;

revoke execute on function public.admin_set_store_orders_open(boolean) from public, anon;
grant execute on function public.admin_set_store_orders_open(boolean) to authenticated;

-- Las semanas se eligen a partir de una fecha y conservan la hora de Costa Rica.
create or replace function public.admin_plan_class_series(
  p_class text, p_starts timestamptz, p_students uuid[], p_offsets integer[], p_save boolean
)
returns table (week_offset integer, starts_at timestamptz, available boolean)
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  minutes integer;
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

  select minutos into minutes from public.class_types where id = p_class;
  if not found then raise exception 'Seleccioná un tipo de clase.'; end if;

  perform pg_advisory_xact_lock(hashtext('agenda_emily'), 1);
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
  where not exists (
    select 1 from public.bookings b join public.class_types c on c.id = b.class_type
    where b.status = 'reservada'
      and b.starts_at < candidate + make_interval(mins => minutes)
      and b.starts_at + make_interval(mins => c.minutos) > candidate
  );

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

revoke execute on function public.admin_plan_class_series(text, timestamptz, uuid[], integer[], boolean) from public, anon;
grant execute on function public.admin_plan_class_series(text, timestamptz, uuid[], integer[], boolean) to authenticated;

create or replace function public.admin_schedule_class(p_class text, p_starts timestamptz, p_students uuid[])
returns void language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform public.admin_plan_class_series(p_class, p_starts, p_students, array[0], true);
end $$;

create or replace function public.submit_store_order(
  p_id uuid, p_name text, p_phone text, p_delivery text, p_address text, p_notes text, p_items jsonb
) returns table(order_number text, order_total bigint)
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  item jsonb;
  product public.products%rowtype;
  quantity integer;
  new_items jsonb := '[]';
  items_total bigint := 0;
  delivery_cost integer;
begin
  if p_id is null or nullif(trim(p_name), '') is null or char_length(p_name) > 100
    or p_phone is null or p_phone !~ '^[0-9]{8}$'
    or coalesce(char_length(p_address), 0) > 400 or coalesce(char_length(p_notes), 0) > 400 then
    raise exception 'Revisá el nombre, el teléfono y los datos de entrega.';
  end if;
  delivery_cost := case p_delivery when 'clase' then 0 when 'gam' then 3000 when 'correos' then 2800 end;
  if delivery_cost is null or (delivery_cost > 0 and nullif(trim(p_address), '') is null) then
    raise exception 'Revisá la opción y la dirección de entrega.';
  end if;
  if jsonb_typeof(p_items) is distinct from 'array' then
    raise exception 'Revisá los artículos de tu carrito.';
  end if;
  if jsonb_array_length(p_items) not between 1 and 40 then
    raise exception 'El pedido debe incluir entre 1 y 40 líneas.';
  end if;
  perform pg_advisory_xact_lock(hashtextextended(p_id::text, 0));
  return query select o.number, o.total from public.store_orders o where o.id = p_id and o.phone = p_phone and o.customer_name = trim(p_name);
  if found then return; end if;
  perform 1 from public.store_settings where singleton and orders_open for share;
  if not found then raise exception 'Los pedidos están pausados por el momento.'; end if;

  for item in select value from jsonb_array_elements(p_items) loop
    if coalesce(item->>'qty', '') !~ '^([1-9]|[1-9][0-9])$' then
      raise exception 'Revisá las cantidades del carrito.';
    end if;
    quantity := (item->>'qty')::integer;
    select * into product from public.products where id = item->>'id' and activo and not agotado;
    if not found or not coalesce(item->>'color' = any(product.colores), false)
      or (coalesce(cardinality(product.tallas), 0) > 0
        and not coalesce(item->>'size' = any(product.tallas), false))
      or (coalesce(cardinality(product.tallas), 0) = 0 and coalesce(item->>'size', '') <> '')
      or item->>'price' is distinct from product.precio::text then
      raise exception 'Cambió el precio o la disponibilidad de un artículo. Revisá tu carrito.';
    end if;
    new_items := new_items || jsonb_build_array(jsonb_build_object(
      'name', product.nombre, 'qty', quantity, 'color', item->>'color',
      'size', item->>'size', 'price', product.precio));
    items_total := items_total + product.precio::bigint * quantity;
  end loop;
  return query insert into public.store_orders as o
    (id, number, customer_name, phone, delivery, address, notes, items, subtotal, total)
    values (p_id, 'BRZ-' || upper(left(replace(p_id::text, '-', ''), 12)), trim(p_name), p_phone, p_delivery,
      case when delivery_cost > 0 then trim(p_address) end, nullif(trim(p_notes), ''),
      new_items, items_total, items_total + delivery_cost)
    returning o.number, o.total;
end $$;
alter table public.products add column if not exists photo_path text;

-- Las fotos comerciales se sirven por URL pública. Solo el personal las administra.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('fotos-productos', 'fotos-productos', true, 1048576, array['image/webp', 'image/jpeg'])
on conflict (id) do update set public = excluded.public,
  file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists "personal carga fotos de productos" on storage.objects;
create policy "personal carga fotos de productos" on storage.objects for insert to authenticated
  with check (bucket_id = 'fotos-productos' and (select public.is_profe())
    and name ~ '^[a-z0-9-]+/[0-9a-f-]{36}\.(webp|jpg)$'
    and exists (select 1 from public.products p where p.id = split_part(name, '/', 1)));

drop policy if exists "personal administra fotos de productos" on storage.objects;
create policy "personal administra fotos de productos" on storage.objects for select to authenticated
  using (bucket_id = 'fotos-productos' and (select public.is_profe()));

drop policy if exists "personal borra fotos de productos sin uso" on storage.objects;
create policy "personal borra fotos de productos sin uso" on storage.objects for delete to authenticated
  using (bucket_id = 'fotos-productos' and (select public.is_profe())
    and not exists (select 1 from public.products p where p.photo_path = name));

create or replace function public.admin_set_product_photo(p_product text, p_photo text, p_previous text)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not public.is_profe() then raise exception 'Esta acción es solo para profesora o soporte.'; end if;
  if p_photo is not null and (
    split_part(p_photo, '/', 1) is distinct from p_product
    or p_photo !~ '^[a-z0-9-]+/[0-9a-f-]{36}\.(webp|jpg)$'
  ) then
    raise exception 'La foto no corresponde a este producto.';
  end if;

  if p_photo is not null then
    perform 1 from storage.objects
    where bucket_id = 'fotos-productos' and name = p_photo for update;
    if not found then raise exception 'No se encontró la foto en Storage. Intentá subirla de nuevo.'; end if;
  end if;

  update public.products set photo_path = p_photo, updated_at = now()
  where id = p_product and (photo_path is not distinct from p_previous or photo_path is not distinct from p_photo);
  if not found then raise exception 'La foto cambió. Volvé a consultar el producto antes de actualizarla.'; end if;
end $$;

revoke execute on function public.admin_set_product_photo(text, text, text) from public, anon;
grant execute on function public.admin_set_product_photo(text, text, text) to authenticated;
alter table public.store_orders
  add column if not exists receipt_link_hash text,
  add column if not exists receipt_link_expires_at timestamptz,
  add column if not exists receipt_upload_slot uuid,
  add column if not exists receipt_path text,
  add column if not exists receipt_received_at timestamptz;

create unique index if not exists store_orders_receipt_link_hash
  on public.store_orders (receipt_link_hash) where receipt_link_hash is not null;

create or replace function public.admin_issue_order_receipt_link(p_order uuid, p_hash text)
returns timestamptz language plpgsql security definer set search_path = public, pg_temp as $$
declare
  expires timestamptz := now() + interval '72 hours';
begin
  if not public.is_profe() then raise exception 'Esta acción es solo para profesora o soporte.'; end if;
  if p_hash is null or p_hash !~ '^[0-9a-f]{64}$' then raise exception 'No se pudo generar el enlace.'; end if;
  update public.store_orders
  set receipt_link_hash = p_hash, receipt_link_expires_at = expires, receipt_upload_slot = gen_random_uuid()
  where id = p_order and status = 'confirmado' and receipt_path is null;
  if not found then raise exception 'Confirmá el pedido antes de generar un enlace para el comprobante.'; end if;
  return expires;
end $$;

create or replace function public.order_receipt_link_details(p_hash text)
returns table (order_number text, order_total bigint, upload_path text, received boolean)
language sql stable security definer set search_path = public, pg_temp as $$
  select o.number, o.total,
    case when o.status = 'confirmado' and o.receipt_path is null
      then 'pedidos/' || o.id::text || '/' || o.receipt_upload_slot::text end,
    o.receipt_path is not null
  from public.store_orders o
  where o.receipt_link_hash = p_hash and o.receipt_link_expires_at > now()
    and (o.status = 'confirmado' or (o.status in ('pagado','entregado') and o.receipt_path is not null));
$$;

create or replace function public.store_order_receipt_submit(p_hash text, p_path text)
returns boolean language plpgsql security definer set search_path = public, pg_temp as $$
declare
  selected_order public.store_orders%rowtype;
begin
  select * into selected_order from public.store_orders o
  where o.receipt_link_hash = p_hash and o.receipt_link_expires_at > now()
  for update;
  if not found or selected_order.status = 'cancelado' then return false; end if;
  if selected_order.receipt_path is not null then return selected_order.receipt_path = p_path; end if;
  if selected_order.status <> 'confirmado' or p_path is distinct from
      'pedidos/' || selected_order.id::text || '/' || selected_order.receipt_upload_slot::text then return false; end if;
  if not exists (
    select 1 from storage.objects where bucket_id = 'comprobantes-pago' and name = p_path
  ) then return false; end if;
  update public.store_orders set receipt_path = p_path, receipt_received_at = now() where id = selected_order.id;
  return true;
end $$;

revoke execute on function public.admin_issue_order_receipt_link(uuid, text) from public, anon;
grant execute on function public.admin_issue_order_receipt_link(uuid, text) to authenticated;
revoke execute on function public.order_receipt_link_details(text),
  public.store_order_receipt_submit(text, text) from public, anon, authenticated;
grant execute on function public.order_receipt_link_details(text),
  public.store_order_receipt_submit(text, text) to service_role;

drop policy if exists "personal descarga comprobantes de pedidos" on storage.objects;
create policy "personal descarga comprobantes de pedidos" on storage.objects for select to authenticated
  using (bucket_id = 'comprobantes-pago' and (select public.is_profe()) and exists (
    select 1 from public.store_orders o where o.receipt_path = name
  ));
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

-- Los pedidos se vinculan a la sesión autenticada o mediante el panel del personal.
alter table public.store_orders
  add column if not exists account_id uuid references auth.users(id) on delete set null;

create index if not exists store_orders_account_created
  on public.store_orders (account_id, created_at desc) where account_id is not null;

create or replace function public.submit_store_order(
  p_id uuid, p_name text, p_phone text, p_delivery text, p_address text, p_notes text, p_items jsonb
) returns table(order_number text, order_total bigint)
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  buyer uuid := auth.uid();
  item jsonb;
  product public.products%rowtype;
  quantity integer;
  new_items jsonb := '[]';
  items_total bigint := 0;
  delivery_cost integer;
begin
  if p_id is null or nullif(trim(p_name), '') is null or char_length(p_name) > 100
    or p_phone is null or p_phone !~ '^[0-9]{8}$'
    or coalesce(char_length(p_address), 0) > 400 or coalesce(char_length(p_notes), 0) > 400 then
    raise exception 'Revisá el nombre, el teléfono y los datos de entrega.';
  end if;
  delivery_cost := case p_delivery when 'clase' then 0 when 'gam' then 3000 when 'correos' then 2800 end;
  if delivery_cost is null or (delivery_cost > 0 and nullif(trim(p_address), '') is null) then
    raise exception 'Revisá la opción y la dirección de entrega.';
  end if;
  if jsonb_typeof(p_items) is distinct from 'array' then
    raise exception 'Revisá los artículos de tu carrito.';
  end if;
  if jsonb_array_length(p_items) not between 1 and 40 then
    raise exception 'El pedido debe incluir entre 1 y 40 líneas.';
  end if;
  perform pg_advisory_xact_lock(hashtextextended(p_id::text, 0));
  return query select o.number, o.total from public.store_orders o
    where o.id = p_id and o.account_id is not distinct from buyer
      and o.phone = p_phone and o.customer_name = trim(p_name);
  if found then return; end if;
  if exists (select 1 from public.store_orders o where o.id = p_id) then
    raise exception 'No se pudo registrar el pedido. Volvé al carrito e intentá de nuevo.';
  end if;
  perform 1 from public.store_settings where singleton and orders_open for share;
  if not found then raise exception 'Los pedidos están pausados por el momento.'; end if;

  for item in select value from jsonb_array_elements(p_items) loop
    if coalesce(item->>'qty', '') !~ '^([1-9]|[1-9][0-9])$' then
      raise exception 'Revisá las cantidades del carrito.';
    end if;
    quantity := (item->>'qty')::integer;
    select * into product from public.products where id = item->>'id' and activo and not agotado;
    if not found or not coalesce(item->>'color' = any(product.colores), false)
      or (coalesce(cardinality(product.tallas), 0) > 0
        and not coalesce(item->>'size' = any(product.tallas), false))
      or (coalesce(cardinality(product.tallas), 0) = 0 and coalesce(item->>'size', '') <> '')
      or item->>'price' is distinct from product.precio::text then
      raise exception 'Cambió el precio o la disponibilidad de un artículo. Revisá tu carrito.';
    end if;
    new_items := new_items || jsonb_build_array(jsonb_build_object(
      'name', product.nombre, 'qty', quantity, 'color', item->>'color',
      'size', item->>'size', 'price', product.precio));
    items_total := items_total + product.precio::bigint * quantity;
  end loop;
  return query insert into public.store_orders as o
    (id, account_id, number, customer_name, phone, delivery, address, notes, items, subtotal, total)
    values (p_id, buyer, 'BRZ-' || upper(left(replace(p_id::text, '-', ''), 12)), trim(p_name), p_phone, p_delivery,
      case when delivery_cost > 0 then trim(p_address) end, nullif(trim(p_notes), ''),
      new_items, items_total, items_total + delivery_cost)
    returning o.number, o.total;
end $$;

revoke all on function public.submit_store_order(uuid,text,text,text,text,text,jsonb) from public;
grant execute on function public.submit_store_order(uuid,text,text,text,text,text,jsonb) to anon, authenticated;

drop function if exists public.my_store_orders();
create function public.my_store_orders()
returns table (number text, created_at timestamptz, delivery text, items jsonb,
  total bigint, status text, receipt_received boolean)
language sql stable security definer set search_path = public, pg_temp as $$
  select o.number, o.created_at, o.delivery, o.items, o.total, o.status, o.receipt_path is not null
  from public.store_orders o
  where o.account_id = auth.uid()
  order by o.created_at desc, o.number desc;
$$;
revoke all on function public.my_store_orders() from public, anon;
grant execute on function public.my_store_orders() to authenticated;

create or replace function public.admin_link_store_order(p_order uuid, p_email text)
returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  buyer uuid;
  linked uuid;
begin
  if not public.is_profe() then raise exception 'Esta acción es solo para profesora o soporte.'; end if;
  select u.id into buyer from auth.users u join public.profiles p on p.id = u.id
    where lower(u.email) = lower(trim(p_email)) and u.email_confirmed_at is not null and p.role = 'alumno';
  if buyer is null then raise exception 'No encontramos una cuenta de cliente con ese correo confirmado.'; end if;
  select o.account_id into linked from public.store_orders o where o.id = p_order for update;
  if not found then raise exception 'No encontramos el pedido.'; end if;
  if linked = buyer then return buyer; end if;
  if linked is not null then raise exception 'Este pedido ya está vinculado a otra cuenta.'; end if;
  update public.store_orders set account_id = buyer where id = p_order;
  return buyer;
end $$;
revoke all on function public.admin_link_store_order(uuid,text) from public, anon;
grant execute on function public.admin_link_store_order(uuid,text) to authenticated;

alter table public.store_orders
  add column if not exists account_receipt_slot uuid not null default gen_random_uuid(),
  add column if not exists receipt_review_note text;

drop function if exists public.my_store_orders();
create function public.my_store_orders()
returns table (number text, created_at timestamptz, delivery text, items jsonb, total bigint,
  status text, receipt_received boolean, receipt_revision uuid, receipt_review_note text)
language sql stable security definer set search_path = public, pg_temp as $$
  select o.number, o.created_at, o.delivery, o.items, o.total, o.status, o.receipt_path is not null,
    case when o.status = 'confirmado' and o.receipt_path is null then o.account_receipt_slot end,
    case when o.status = 'confirmado' then o.receipt_review_note end
  from public.store_orders o
  where o.account_id = auth.uid()
  order by o.created_at desc, o.number desc;
$$;
revoke all on function public.my_store_orders() from public, anon;
grant execute on function public.my_store_orders() to authenticated;

create or replace function public.account_order_receipt_details(p_number text, p_revision uuid)
returns table (upload_path text, received boolean)
language sql stable security definer set search_path = public, pg_temp as $$
  select case when o.receipt_path is null then p.path end, o.receipt_path is not null
  from public.store_orders o
  cross join lateral (select 'pedidos/' || o.id::text || '/' || o.account_receipt_slot::text as path) p
  where o.number = p_number and o.account_id = auth.uid() and o.account_receipt_slot = p_revision
    and ((o.status = 'confirmado' and o.receipt_path is null)
      or (o.status in ('confirmado', 'pagado', 'entregado') and o.receipt_path = p.path));
$$;

create or replace function public.submit_account_order_receipt(p_number text, p_revision uuid)
returns boolean language plpgsql security definer set search_path = public, pg_temp as $$
declare
  selected_order public.store_orders%rowtype;
  target_path text;
begin
  select * into selected_order from public.store_orders o
  where o.number = p_number and o.account_id = auth.uid() and o.account_receipt_slot = p_revision
  for update;
  if not found or selected_order.status not in ('confirmado', 'pagado', 'entregado') then return false; end if;
  target_path := 'pedidos/' || selected_order.id::text || '/' || p_revision::text;
  if selected_order.receipt_path is not null then return selected_order.receipt_path = target_path; end if;
  if selected_order.status <> 'confirmado' or not exists (
    select 1 from storage.objects where bucket_id = 'comprobantes-pago' and name = target_path
  ) then return false; end if;
  update public.store_orders set receipt_path = target_path, receipt_received_at = now(), receipt_review_note = null
  where id = selected_order.id;
  return true;
end $$;

create or replace function public.admin_request_order_receipt_replacement(p_order uuid, p_path text, p_note text)
returns uuid language plpgsql security definer set search_path = public, pg_temp as $$
declare
  revision uuid := gen_random_uuid();
begin
  if not public.is_profe() then raise exception 'Esta acción es solo para profesora o soporte.'; end if;
  if char_length(coalesce(trim(p_note), '')) not between 1 and 300 then
    raise exception 'Escribí un motivo de hasta 300 caracteres.';
  end if;
  update public.store_orders
  set receipt_path = null, receipt_received_at = null, receipt_review_note = trim(p_note),
      account_receipt_slot = revision, receipt_link_hash = null,
      receipt_link_expires_at = null, receipt_upload_slot = null
  where id = p_order and status = 'confirmado' and receipt_path = p_path;
  if not found then raise exception 'El comprobante o el pedido cambió. Actualizá la bandeja e intentá de nuevo.'; end if;
  return revision;
end $$;

revoke all on function public.account_order_receipt_details(text,uuid),
  public.submit_account_order_receipt(text,uuid), public.admin_request_order_receipt_replacement(uuid,text,text)
  from public, anon;
grant execute on function public.account_order_receipt_details(text,uuid),
  public.submit_account_order_receipt(text,uuid), public.admin_request_order_receipt_replacement(uuid,text,text)
  to authenticated;

create or replace function public.store_order_receipt_submit(p_hash text, p_path text)
returns boolean language plpgsql security definer set search_path = public, pg_temp as $$
declare
  selected_order public.store_orders%rowtype;
begin
  select * into selected_order from public.store_orders o
  where o.receipt_link_hash = p_hash and o.receipt_link_expires_at > now()
  for update;
  if not found or selected_order.status = 'cancelado' then return false; end if;
  if selected_order.receipt_path is not null then return selected_order.receipt_path = p_path; end if;
  if selected_order.status <> 'confirmado' or p_path is distinct from
      'pedidos/' || selected_order.id::text || '/' || selected_order.receipt_upload_slot::text then return false; end if;
  if not exists (
    select 1 from storage.objects where bucket_id = 'comprobantes-pago' and name = p_path
  ) then return false; end if;
  update public.store_orders set receipt_path = p_path, receipt_received_at = now(), receipt_review_note = null where id = selected_order.id;
  return true;
end $$;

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

-- Integridad operativa del 2026-12-03 · 20261203160000_integridad_agenda.sql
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

-- Integridad operativa del 2026-12-03 · 20261203161000_pedidos_revision.sql
create index if not exists store_orders_receipt_queue
  on public.store_orders (receipt_received_at desc nulls last, id desc)
  where status = 'confirmado' and receipt_path is not null;
create index if not exists store_orders_history
  on public.store_orders (created_at desc, id desc);

create extension if not exists unaccent with schema extensions;
create or replace function public.panel_store_orders(p_review boolean, p_search text)
returns setof public.store_orders
language sql stable security invoker set search_path = public, extensions, pg_temp as $$
  select o.* from public.store_orders o
  where (not p_review or (o.status = 'confirmado' and o.receipt_path is not null))
    and (coalesce(trim(p_search), '') = '' or strpos(
      unaccent(lower(concat_ws(' ', o.number, o.customer_name, o.phone, o.status))),
      unaccent(lower(trim(p_search)))) > 0);
$$;
revoke all on function public.panel_store_orders(boolean,text) from public, anon;
grant execute on function public.panel_store_orders(boolean,text) to authenticated;

revoke update(status) on public.store_orders from authenticated;
drop policy if exists "personal actualiza pedidos" on public.store_orders;

create or replace function public.admin_set_order_status(
  p_order uuid, p_previous text, p_status text, p_revision uuid, p_path text, p_bank_verified boolean
) returns public.store_orders
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  current_order public.store_orders%rowtype;
begin
  if not public.is_profe() then raise exception 'Esta acción es solo para profesora o soporte.'; end if;
  select * into current_order from public.store_orders where id = p_order for update;
  if not found or p_previous is distinct from current_order.status
      or p_revision is distinct from current_order.account_receipt_slot
      or p_path is distinct from current_order.receipt_path then
    raise exception 'El pedido o el comprobante cambió. Actualizá la bandeja.';
  end if;
  if not coalesce(case current_order.status
    when 'recibido' then p_status in ('confirmado','cancelado')
    when 'confirmado' then p_status = 'cancelado' or (p_status = 'pagado' and p_bank_verified is true)
    when 'pagado' then p_status = 'entregado'
    when 'cancelado' then p_status = 'recibido'
    else false end, false) then
    raise exception 'Ese cambio de estado no está permitido.';
  end if;
  update public.store_orders set status = p_status,
    receipt_link_hash = case when p_status in ('cancelado','recibido') then null else receipt_link_hash end,
    receipt_link_expires_at = case when p_status in ('cancelado','recibido') then null else receipt_link_expires_at end,
    receipt_upload_slot = case when p_status in ('cancelado','recibido') then null else receipt_upload_slot end,
    account_receipt_slot = case when p_status in ('cancelado','recibido') then gen_random_uuid() else account_receipt_slot end,
    receipt_path = case when p_status = 'recibido' then null else receipt_path end,
    receipt_received_at = case when p_status = 'recibido' then null else receipt_received_at end,
    receipt_review_note = case when p_status = 'recibido' then null else receipt_review_note end
  where id = p_order returning * into current_order;
  return current_order;
end $$;
revoke all on function public.admin_set_order_status(uuid,text,text,uuid,text,boolean) from public, anon;
grant execute on function public.admin_set_order_status(uuid,text,text,uuid,text,boolean) to authenticated;

create table if not exists public.store_order_link_history (
  id bigint generated always as identity primary key,
  order_id uuid not null references public.store_orders(id) on delete cascade,
  previous_account uuid,
  new_account uuid not null,
  decided_by uuid not null,
  reason text not null,
  decided_at timestamptz not null default now()
);
alter table public.store_order_link_history enable row level security;
revoke all on public.store_order_link_history from public, anon, authenticated;

-- La persona de soporte confirma por el teléfono que ya figura en el pedido.
-- El servidor exige además que el teléfono de la cuenta y el del pedido coincidan.
drop function if exists public.admin_link_store_order(uuid,text);
create or replace function public.admin_link_store_order(
  p_order uuid, p_email text, p_phone text, p_previous uuid, p_reason text
) returns public.store_orders
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  buyer uuid;
  current_order public.store_orders%rowtype;
begin
  if not public.is_profe() then raise exception 'Esta acción es solo para profesora o soporte.'; end if;
  if char_length(coalesce(trim(p_reason), '')) not between 1 and 300 then
    raise exception 'Registrá cómo verificaste el contacto del pedido.';
  end if;
  select * into current_order from public.store_orders where id = p_order for update;
  if not found or current_order.account_id is distinct from p_previous then
    raise exception 'El pedido cambió. Actualizá la bandeja.';
  end if;
  if p_phone is distinct from current_order.phone then
    raise exception 'El teléfono confirmado debe coincidir con el del pedido.';
  end if;
  select u.id into buyer from auth.users u join public.profiles p on p.id = u.id
    where lower(u.email) = lower(trim(p_email)) and u.email_confirmed_at is not null
      and p.role = 'alumno' and regexp_replace(p.phone, '[^0-9]', '', 'g') = current_order.phone;
  if buyer is null then raise exception 'No encontramos una cuenta de cliente confirmada con ese correo y teléfono.'; end if;
  if current_order.account_id = buyer then return current_order; end if;
  insert into public.store_order_link_history(order_id, previous_account, new_account, decided_by, reason)
  values (p_order, current_order.account_id, buyer, auth.uid(), trim(p_reason));
  update public.store_orders set account_id = buyer, account_receipt_slot = gen_random_uuid(),
    receipt_link_hash = null, receipt_link_expires_at = null, receipt_upload_slot = null
    where id = p_order returning * into current_order;
  return current_order;
end $$;
revoke all on function public.admin_link_store_order(uuid,text,text,uuid,text) from public, anon;
grant execute on function public.admin_link_store_order(uuid,text,text,uuid,text) to authenticated;

-- Integridad operativa del 2026-12-03 · 20261203162000_mensualidad_comprobante.sql
drop policy if exists "familia adjunta comprobante" on storage.objects;
create policy "familia adjunta comprobante" on storage.objects for insert to authenticated
  with check (bucket_id = 'comprobantes-pago' and exists (
    select 1 from public.payments p
    where p.account_id = (select auth.uid()) and (p.status = 'pendiente' or (p.status = 'en revisión' and p.receipt_submitted_at is null))
      and name = p.account_id::text || '/' || p.id::text || '/' || p.receipt_slot::text
  ));

create or replace function public.submit_payment_receipt(p_payment uuid, p_slot uuid)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare
  payment public.payments%rowtype;
begin
  select * into payment from public.payments
  where id = p_payment and account_id = auth.uid() and receipt_slot = p_slot for update;
  if not found then raise exception 'El pago cambió. Actualizá la página e intentá de nuevo.'; end if;
  if payment.status = 'en revisión' and payment.receipt_submitted_at is not null then return; end if;
  if payment.status not in ('pendiente', 'en revisión') then raise exception 'Este pago ya cambió de estado.'; end if;

  if not exists (
    select 1 from storage.objects o where o.bucket_id = 'comprobantes-pago'
      and o.name = payment.account_id::text || '/' || payment.id::text || '/' || p_slot::text
  ) then raise exception 'Falta adjuntar el comprobante.'; end if;

  update public.payments
  set status = 'en revisión', receipt_submitted_at = now(), receipt_review_note = null
  where id = p_payment;
end $$;

-- Integridad operativa del 2026-12-03 · 20261203163000_privacidad_registro.sql
alter table public.profiles
  add column if not exists privacy_version text,
  add column if not exists privacy_accepted_at timestamptz;

create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  m jsonb := coalesce(new.raw_user_meta_data, '{}'::jsonb);
  account_name text := nullif(trim(m->>'name'), '');
  phone_number text := coalesce(m->>'phone', '');
  student_name text := nullif(trim(m->>'student_name'), '');
  student_age text := nullif(trim(m->>'student_age'), '');
  accepted boolean := m->>'privacy_version' is not distinct from '2026-11-22';
begin
  if m ?| array['name','phone','student_name','student_age','is_self','privacy_version'] then
    if not accepted or jsonb_typeof(m->'name') is distinct from 'string'
        or jsonb_typeof(m->'phone') is distinct from 'string'
        or char_length(coalesce(account_name, '')) not between 1 and 100
        or phone_number !~ '^[0-9]{8}$'
        or (m ? 'is_self' and jsonb_typeof(m->'is_self') is distinct from 'boolean')
        or (student_name is null and (student_age is not null or m->>'is_self' = 'true'))
        or (student_name is not null and (
          jsonb_typeof(m->'student_name') is distinct from 'string'
          or jsonb_typeof(m->'student_age') is distinct from 'string'
          or char_length(student_name) > 100 or char_length(coalesce(student_age, '')) not between 1 and 40
        )) then
      raise exception 'Revisá los datos del registro y la aceptación de privacidad.';
    end if;
  end if;
  insert into public.profiles (id, name, email, phone, privacy_version, privacy_accepted_at)
  values (new.id,
    coalesce(account_name, nullif(left(split_part(coalesce(new.email, ''), '@', 1), 100), ''), 'Alumno'),
    coalesce(new.email, ''), phone_number,
    case when accepted then '2026-11-22' end, case when accepted then now() end)
  on conflict (id) do nothing;
  if student_name is not null then
    insert into public.students (account_id, name, age, is_self)
    values (new.id, student_name, student_age, coalesce(m->>'is_self' = 'true', false));
  end if;
  return new;
end $$;

-- Integridad operativa del 2026-12-03 · 20261203164000_cuotas_publicas.sql
create table if not exists public.public_submission_quota (
  channel text not null,
  subject_hash text not null,
  window_started_at timestamptz not null,
  uses integer not null,
  primary key (channel, subject_hash, window_started_at)
);
alter table public.public_submission_quota enable row level security;
revoke all on public.public_submission_quota from public, anon, authenticated;

create or replace function public.take_public_quota(p_channel text, p_subject text, p_window text, p_limit integer)
returns boolean language plpgsql set search_path = public, extensions, pg_temp as $$
begin
  delete from public.public_submission_quota where window_started_at < now() - interval '2 days';
  insert into public.public_submission_quota as q(channel, subject_hash, window_started_at, uses)
  values (p_channel, encode(digest(p_subject, 'sha256'), 'hex'), date_trunc(p_window, now(), 'UTC'), 1)
  on conflict (channel, subject_hash, window_started_at) do update
    set uses = q.uses + 1 where q.uses < p_limit;
  return found;
end $$;
revoke all on function public.take_public_quota(text,text,text,integer) from public, anon, authenticated;

revoke insert on public.contact_messages from anon, authenticated;
revoke insert(nombre, telefono, correo, motivo, mensaje) on public.contact_messages from anon, authenticated;
drop policy if exists "enviar mensaje" on public.contact_messages;

create or replace function public.submit_contact_message(
  p_nombre text, p_telefono text, p_correo text, p_motivo text, p_mensaje text
) returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare
  phone text := nullif(trim(p_telefono), '');
  email text := nullif(lower(trim(p_correo)), '');
  digits text := regexp_replace(phone, '[^0-9]', '', 'g');
begin
  if (phone is null and email is null)
      or (phone is not null and (phone !~ '^[0-9+() .-]{8,30}$' or length(digits) not between 8 and 15))
      or (email is not null and (length(email) > 255 or email !~ '^[^[:space:]@]+@[^[:space:]@]+[.][^[:space:]@]+$'))
      or char_length(coalesce(trim(p_nombre), '')) not between 1 and 100
      or char_length(coalesce(trim(p_mensaje), '')) not between 1 and 1500
      or char_length(trim(p_motivo)) > 60 then
    raise exception 'Revisá el mensaje y el teléfono o correo de contacto.';
  end if;
  if not public.take_public_quota('contact-minute', 'all', 'minute', 20)
      or not public.take_public_quota('contact-hour', coalesce(digits, email), 'hour', 5) then
    raise exception 'Hay muchos mensajes recientes. Esperá un momento o escribile a Emily.';
  end if;
  insert into public.contact_messages(nombre, telefono, correo, motivo, mensaje)
    values (trim(p_nombre), phone, email, nullif(trim(p_motivo), ''), trim(p_mensaje));
end $$;
revoke all on function public.submit_contact_message(text,text,text,text,text) from public;
grant execute on function public.submit_contact_message(text,text,text,text,text) to anon, authenticated;

create or replace function public.take_recommendation_quota()
returns boolean language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not public.take_public_quota('recommend-day', 'all', 'day', 60)
      or not public.take_public_quota('recommend-minute', 'all', 'minute', 6) then
    raise exception using errcode = 'PT429', message = 'Cuota de recomendaciones agotada.';
  end if;
  return true;
end $$;
revoke all on function public.take_recommendation_quota() from public, anon, authenticated;
grant execute on function public.take_recommendation_quota() to service_role;

create or replace function public.submit_store_order(
  p_id uuid, p_name text, p_phone text, p_delivery text, p_address text, p_notes text, p_items jsonb
) returns table(order_number text, order_total bigint)
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  buyer uuid := auth.uid();
  item jsonb;
  product public.products%rowtype;
  quantity integer;
  new_items jsonb := '[]';
  items_total bigint := 0;
  delivery_cost integer;
begin
  if p_id is null or nullif(trim(p_name), '') is null or char_length(p_name) > 100
    or p_phone is null or p_phone !~ '^[0-9]{8}$'
    or coalesce(char_length(p_address), 0) > 400 or coalesce(char_length(p_notes), 0) > 400 then
    raise exception 'Revisá el nombre, el teléfono y los datos de entrega.';
  end if;
  delivery_cost := case p_delivery when 'clase' then 0 when 'gam' then 3000 when 'correos' then 2800 end;
  if delivery_cost is null or (delivery_cost > 0 and nullif(trim(p_address), '') is null) then
    raise exception 'Revisá la opción y la dirección de entrega.';
  end if;
  if jsonb_typeof(p_items) is distinct from 'array' then
    raise exception 'Revisá los artículos de tu carrito.';
  end if;
  if jsonb_array_length(p_items) not between 1 and 40 then
    raise exception 'El pedido debe incluir entre 1 y 40 líneas.';
  end if;
  perform pg_advisory_xact_lock(hashtextextended(p_id::text, 0));
  return query select o.number, o.total from public.store_orders o
    where o.id = p_id and o.account_id is not distinct from buyer
      and o.phone = p_phone and o.customer_name = trim(p_name);
  if found then return; end if;
  if exists (select 1 from public.store_orders o where o.id = p_id) then
    raise exception 'No se pudo registrar el pedido. Volvé al carrito e intentá de nuevo.';
  end if;
  perform 1 from public.store_settings where singleton and orders_open for share;
  if not found then raise exception 'Los pedidos están pausados por el momento.'; end if;

  if not public.take_public_quota('order-minute', 'all', 'minute', 20)
      or not public.take_public_quota('order-hour', p_phone, 'hour', 5) then
    raise exception 'Hay muchos pedidos recientes. Esperá un momento o escribile a Emily.';
  end if;

  for item in select value from jsonb_array_elements(p_items) loop
    if coalesce(item->>'qty', '') !~ '^([1-9]|[1-9][0-9])$' then
      raise exception 'Revisá las cantidades del carrito.';
    end if;
    quantity := (item->>'qty')::integer;
    select * into product from public.products where id = item->>'id' and activo and not agotado;
    if not found or not coalesce(item->>'color' = any(product.colores), false)
      or (coalesce(cardinality(product.tallas), 0) > 0
        and not coalesce(item->>'size' = any(product.tallas), false))
      or (coalesce(cardinality(product.tallas), 0) = 0 and coalesce(item->>'size', '') <> '')
      or item->>'price' is distinct from product.precio::text then
      raise exception 'Cambió el precio o la disponibilidad de un artículo. Revisá tu carrito.';
    end if;
    new_items := new_items || jsonb_build_array(jsonb_build_object(
      'name', product.nombre, 'qty', quantity, 'color', item->>'color',
      'size', item->>'size', 'price', product.precio));
    items_total := items_total + product.precio::bigint * quantity;
  end loop;
  return query insert into public.store_orders as o
    (id, account_id, number, customer_name, phone, delivery, address, notes, items, subtotal, total)
    values (p_id, buyer, 'BRZ-' || upper(left(replace(p_id::text, '-', ''), 12)), trim(p_name), p_phone, p_delivery,
      case when delivery_cost > 0 then trim(p_address) end, nullif(trim(p_notes), ''),
      new_items, items_total, items_total + delivery_cost)
    returning o.number, o.total;
end $$;

-- El UUID completo se conservó al enviar el pedido y permite recuperar
-- el número y el total para la misma cuenta, incluso con la tienda pausada.
create or replace function public.recover_store_order(p_id uuid)
returns table(order_number text, order_total bigint)
language sql stable security definer set search_path = public, pg_temp as $$
  select o.number, o.total from public.store_orders o
  where o.id = p_id and o.account_id is not distinct from auth.uid();
$$;
revoke all on function public.recover_store_order(uuid) from public;
grant execute on function public.recover_store_order(uuid) to anon, authenticated;

-- Integridad operativa del 2026-12-03 · 20261203165000_comprobantes_intentos.sql
-- Cada intento usa una ruta inmutable que incluye el SHA-256 del archivo.
-- Se conserva la lectura y el reintento de comprobantes guardados con el esquema anterior.
create or replace function public.account_order_receipt_details(p_number text, p_revision uuid)
returns table (upload_path text, received boolean)
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(o.receipt_path, p.path), o.receipt_path is not null
  from public.store_orders o
  cross join lateral (select 'pedidos/' || o.id::text || '/' || o.account_receipt_slot::text as path) p
  where o.number = p_number and o.account_id = auth.uid() and o.account_receipt_slot = p_revision
    and ((o.status = 'confirmado' and o.receipt_path is null)
      or (o.status in ('confirmado','pagado','entregado')
          and (o.receipt_path = p.path or o.receipt_path like p.path || '/%')));
$$;

create or replace function public.order_receipt_link_details(p_hash text)
returns table (order_number text, order_total bigint, upload_path text, received boolean)
language sql stable security definer set search_path = public, pg_temp as $$
  select o.number, o.total, coalesce(o.receipt_path,
    'pedidos/' || o.id::text || '/' || o.receipt_upload_slot::text), o.receipt_path is not null
  from public.store_orders o
  where o.receipt_link_hash = p_hash and o.receipt_link_expires_at > now()
    and (o.status = 'confirmado' or (o.status in ('pagado','entregado') and o.receipt_path is not null));
$$;

create or replace function public.record_order_receipt(p_order uuid, p_prefix text, p_digest text)
returns boolean language plpgsql set search_path = public, pg_temp as $$
declare
  current_order public.store_orders%rowtype;
  target_path text := p_prefix || '/' || p_digest;
begin
  if p_digest is null or p_digest !~ '^[0-9a-f]{64}$' or target_path is null then return false; end if;
  select * into current_order from public.store_orders where id = p_order for update;
  if not found or current_order.status not in ('confirmado','pagado','entregado') then return false; end if;
  if current_order.receipt_path is not null then return current_order.receipt_path = target_path; end if;
  if current_order.status <> 'confirmado' or not exists (
    select 1 from storage.objects where bucket_id = 'comprobantes-pago' and name = target_path
      and created_at > now() - interval '7 days'
  ) then return false; end if;
  update public.store_orders set receipt_path = target_path, receipt_received_at = now(), receipt_review_note = null
    where id = p_order;
  return true;
end $$;
revoke all on function public.record_order_receipt(uuid,text,text) from public, anon, authenticated;

drop function if exists public.submit_account_order_receipt(text,uuid);
create or replace function public.submit_account_order_receipt(p_number text, p_revision uuid, p_digest text)
returns boolean language plpgsql security definer set search_path = public, pg_temp as $$
declare selected_id uuid;
begin
  select id into selected_id from public.store_orders
    where number = p_number and account_id = auth.uid() and account_receipt_slot = p_revision for update;
  if not found then return false; end if;
  return public.record_order_receipt(selected_id, 'pedidos/' || selected_id || '/' || p_revision, p_digest);
end $$;
revoke all on function public.submit_account_order_receipt(text,uuid,text) from public, anon;
grant execute on function public.submit_account_order_receipt(text,uuid,text) to authenticated;

drop function if exists public.store_order_receipt_submit(text,text);
create or replace function public.record_link_order_receipt(p_hash text, p_digest text)
returns boolean language plpgsql security definer set search_path = public, pg_temp as $$
declare selected_order public.store_orders%rowtype;
begin
  select * into selected_order from public.store_orders
    where receipt_link_hash = p_hash and receipt_link_expires_at > now() for update;
  if not found then return false; end if;
  return public.record_order_receipt(selected_order.id,
    'pedidos/' || selected_order.id || '/' || selected_order.receipt_upload_slot, p_digest);
end $$;
revoke all on function public.record_link_order_receipt(text,text) from public, anon, authenticated;
grant execute on function public.record_link_order_receipt(text,text) to service_role;

-- Solo Storage API elimina los binarios. Se deja un día entre el vencimiento
-- de una vinculación tardía y la limpieza para evitar carreras con subidas.
create or replace function public.orphan_order_receipts()
returns table(name text) language sql stable security definer set search_path = public, pg_temp as $$
  select obj.name from storage.objects obj
  where obj.bucket_id = 'comprobantes-pago' and obj.name like 'pedidos/%'
    and obj.created_at < now() - interval '8 days'
    and not exists (select 1 from public.store_orders o where o.receipt_path = obj.name)
  order by obj.created_at, obj.id limit 25;
$$;
revoke all on function public.orphan_order_receipts() from public, anon, authenticated;
grant execute on function public.orphan_order_receipts() to service_role;
