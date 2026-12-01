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

create or replace function public.my_store_orders()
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
