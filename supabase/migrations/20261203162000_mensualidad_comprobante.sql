begin;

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

commit;
