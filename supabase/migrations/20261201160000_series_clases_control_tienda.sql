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
