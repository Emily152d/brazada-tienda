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
