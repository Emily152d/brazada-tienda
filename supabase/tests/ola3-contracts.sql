-- Ejecutar únicamente en una base local cargada con schema.sql.
begin;
create temporary view ola3_contracts as
select 'F01-F02' as hallazgo,
  to_regprocedure('public.agenda_slot_available(text,timestamp with time zone,uuid[],uuid[],boolean)') is not null as cumple
union all select 'F03', position('self_service_open' in pg_get_functiondef('public.slot_counts(timestamptz,timestamptz)'::regprocedure)) > 0
union all select 'F04', to_regclass('public.store_orders_receipt_queue') is not null
union all select 'F05', not has_column_privilege('authenticated','public.store_orders','status','update')
union all select 'F06', to_regprocedure('public.orphan_order_receipts()') is not null
union all select 'F07', position('receipt_submitted_at IS NULL' in coalesce((
  select with_check from pg_policies where schemaname='storage' and tablename='objects' and policyname='familia adjunta comprobante'
),'')) > 0
union all select 'F09', exists (select 1 from information_schema.columns where table_schema='public' and table_name='profiles' and column_name='privacy_accepted_at')
union all select 'F10', not has_column_privilege('anon','public.contact_messages','nombre','insert')
union all select 'F11', to_regprocedure('public.recover_store_order(uuid)') is not null
union all select 'F12', to_regprocedure('public.admin_link_store_order(uuid,text,text,uuid,text)') is not null
union all select 'F16', to_regprocedure('public.take_recommendation_quota()') is not null;

table ola3_contracts;
do $$ begin
  if exists (select 1 from ola3_contracts where not cumple) then
    raise exception 'Faltan contratos de la ola 3.';
  end if;
end $$;
rollback;
