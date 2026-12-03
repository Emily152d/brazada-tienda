begin;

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

commit;
