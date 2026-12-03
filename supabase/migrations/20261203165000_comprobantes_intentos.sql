begin;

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

commit;
