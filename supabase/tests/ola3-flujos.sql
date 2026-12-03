-- Pruebas transaccionales. Ejecutar solo con datos sintéticos en Supabase local.
begin;
set local plpgsql.check_asserts = on;
do $$
declare
  owner_id uuid := gen_random_uuid();
  coach_id uuid := gen_random_uuid();
  buyer_id uuid := gen_random_uuid();
  first_student uuid;
  second_student uuid;
  starts timestamptz := (date_trunc('day', now() at time zone 'America/Costa_Rica') + interval '2 days 10 hours') at time zone 'America/Costa_Rica';
  latest public.store_orders%rowtype;
  payment public.payments%rowtype;
  family_booking public.bookings%rowtype;
  old_order uuid := gen_random_uuid();
  receipt_order uuid := gen_random_uuid();
  cart_id uuid := gen_random_uuid();
  cart jsonb;
  result record;
  blocked boolean;
begin
  insert into auth.users(id, email, email_confirmed_at, raw_user_meta_data)
  values
    (owner_id,'familia@example.invalid',now(),'{"name":"Familia sintética","phone":"20000001","student_name":"Estudiante A","student_age":"9 años","is_self":false,"privacy_version":"2026-11-22"}'),
    (coach_id,'entrenadora@example.invalid',now(),'{}'),
    (buyer_id,'compradora@example.invalid',now(),'{"name":"Compradora sintética","phone":"20000002","is_self":false,"privacy_version":"2026-11-22"}');
  update public.profiles set role='profe' where id=coach_id;
  select id into first_student from public.students where account_id=owner_id;
  insert into public.students(account_id,name,age) values(owner_id,'Estudiante B','10 años') returning id into second_student;
  assert first_student is not null and exists (
    select 1 from public.profiles where id=owner_id and privacy_version='2026-11-22' and privacy_accepted_at is not null
  ), 'F09: aceptación junto al registro';

  blocked := false;
  begin
    insert into auth.users(id,email,raw_user_meta_data)
    values(gen_random_uuid(),'sin-consentimiento@example.invalid',
      '{"name":"Registro sintético","phone":"20000003","student_name":"Estudiante","student_age":"8 años"}');
  exception when raise_exception then blocked := true;
  end;
  assert blocked, 'F09: alta de ficha sin versión de privacidad se rechaza';

  insert into public.schedule(weekday,start_time,class_type)
  values (extract(dow from starts at time zone 'America/Costa_Rica'), '10:00', 'ninos-inicio')
  on conflict do nothing;
  update public.booking_settings set self_service_open=true;
  perform set_config('request.jwt.claim.sub',owner_id::text,true);
  family_booking := public.book_class(first_student,'ninos-inicio',starts);
  assert family_booking.student_id=first_student, 'F01: alta familiar';
  assert public.agenda_slot_available('ninos-inicio',starts,array[second_student],'{}',true), 'F01: cupo compartido normal';
  assert not public.agenda_slot_available('privada',starts+interval '15 minutes',array[second_student],'{}',false), 'F01: intervalo ocupado';
  assert not public.agenda_slot_available('privada',starts+interval '1 day',array[first_student,second_student],'{}',false), 'F02: privada tiene cupo 1';
  perform set_config('request.jwt.claim.sub',coach_id::text,true);
  perform public.admin_schedule_class('privada',starts+interval '1 day 5 minutes',array[second_student]);
  assert (select count(*)=1 and min(taken)=1 from public.slot_counts(starts-interval '1 hour',starts+interval '3 days')), 'F03: solo catálogo';
  update public.booking_settings set self_service_open=false;
  assert not exists (select from public.slot_counts(starts-interval '1 hour',starts+interval '3 days')), 'F03: agenda pausada';

  insert into public.store_orders(id,number,customer_name,phone,delivery,items,subtotal,total,created_at,status,receipt_path,receipt_received_at)
  values(old_order,'BRZ-000000000001','Pedido sintético de Abril','20000001','clase','[]',1,1,now()-interval '1 year','confirmado','pedidos/calidad/antiguo',now());
  insert into public.store_orders(id,number,customer_name,phone,delivery,items,subtotal,total)
  select gen_random_uuid(),'TEST-'||n,'Pedido sintético','20000002','clase','[]',1,1 from generate_series(1,301) n;
  assert exists (select from public.panel_store_orders(true,'ábril') where id=old_order), 'F04: cola y búsqueda fuera de la página histórica';
  assert (select count(*)=302 from public.panel_store_orders(false,'') where id=old_order or number like 'TEST-%'), 'F04: histórico completo disponible con paginación';

  insert into storage.objects(bucket_id,name,created_at) values
    ('comprobantes-pago','pedidos/calidad/antiguo',now()-interval '9 days'),
    ('comprobantes-pago','pedidos/calidad/huérfano',now()-interval '9 days'),
    ('comprobantes-pago','pedidos/calidad/reciente',now()-interval '1 day');
  assert (select array_agg(name)=array['pedidos/calidad/huérfano'] from public.orphan_order_receipts()), 'F06: solo huérfanos vencidos';

  insert into public.store_orders(id,number,customer_name,phone,delivery,items,subtotal,total,status,account_id)
  values(receipt_order,'BRZ-000000000002','Pedido sintético','20000001','clase','[]',1,1,'confirmado',buyer_id)
  returning * into latest;
  latest := public.admin_link_store_order(receipt_order,'familia@example.invalid','20000001',buyer_id,'Confirmación sintética por el número original');
  assert latest.account_id=owner_id and exists (
    select from public.store_order_link_history where order_id=receipt_order and previous_account=buyer_id and decided_by=coach_id
  ), 'F12: corrección documentada';
  perform public.admin_issue_order_receipt_link(receipt_order,repeat('1',64));
  latest := public.admin_set_order_status(receipt_order,'confirmado','cancelado',latest.account_receipt_slot,null,false);
  assert latest.receipt_link_hash is null and latest.receipt_upload_slot is null, 'F05: se invalida enlace al cancelar';
  latest := public.admin_set_order_status(receipt_order,'cancelado','recibido',latest.account_receipt_slot,null,false);
  latest := public.admin_set_order_status(receipt_order,'recibido','confirmado',latest.account_receipt_slot,null,false);
  assert latest.status='confirmado' and latest.receipt_link_expires_at is null, 'F05: reapertura reinicia el enlace';
  latest := public.admin_set_order_status(receipt_order,'confirmado','pagado',latest.account_receipt_slot,null,true);
  assert latest.status='pagado', 'F05: confirmar el depósito sin archivo sigue disponible';

  perform set_config('request.jwt.claim.sub',owner_id::text,true);
  insert into public.payments(account_id,year,month,amount,due_date,status)
    values(owner_id,2026,11,1,'2026-11-05','pendiente') returning * into payment;
  perform public.report_payment(payment.id);
  insert into storage.objects(bucket_id,name)
    values('comprobantes-pago',owner_id||'/'||payment.id||'/'||payment.receipt_slot);
  perform public.submit_payment_receipt(payment.id,payment.receipt_slot);
  assert exists(select from public.payments where id=payment.id and receipt_submitted_at is not null), 'F07: WhatsApp seguido de archivo';

  assert (select order_number='BRZ-000000000002' from public.recover_store_order(receipt_order)), 'F11: recuperar por clave y cuenta';
  perform public.submit_contact_message('Contacto sintético',null,'contacto@example.invalid','Lista de espera','Disponibilidad sintética');
  assert exists(select from public.contact_messages where correo='contacto@example.invalid'), 'F10: canal de contacto validado';
  select jsonb_build_array(jsonb_build_object('id',p.id,'qty',1,'color',p.colores[1],
    'size',coalesce(p.tallas[1],''),'price',p.precio)) into cart
    from public.products p where p.activo and not p.agotado limit 1;
  update public.store_settings set orders_open=true;
  perform set_config('request.jwt.claim.sub','',true);
  select * into result from public.submit_store_order(cart_id,'Invitada sintética','20000008','clase',null,null,cart);
  assert result.order_number is not null, 'F10: pedido invitado se conserva';
  assert (select order_number=result.order_number from public.submit_store_order(
    cart_id,'Invitada sintética','20000008','clase',null,null,cart)), 'F11: reintento idempotente del pedido invitado';
  assert (select count(*)=1 from public.store_orders where id=cart_id), 'F11: solo se escribe un pedido';
  delete from public.public_submission_quota where channel in ('recommend-day','recommend-minute');
  for n in 1..6 loop
    perform public.take_recommendation_quota();
  end loop;
  blocked := false;
  begin
    perform public.take_recommendation_quota();
  exception when sqlstate 'PT429' then blocked := true;
  end;
  assert blocked, 'F16: cuota devuelve 429';

  raise notice 'Flujos SQL aprobados: F01–F07, F09–F12 y F16.';
end $$;
rollback;
