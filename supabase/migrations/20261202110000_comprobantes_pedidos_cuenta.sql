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
