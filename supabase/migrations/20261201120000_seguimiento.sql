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
