begin;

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

commit;
