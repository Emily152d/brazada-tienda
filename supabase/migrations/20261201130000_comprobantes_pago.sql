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
