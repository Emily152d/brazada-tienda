begin;

alter table public.profiles
  add column if not exists privacy_version text,
  add column if not exists privacy_accepted_at timestamptz;

create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  m jsonb := coalesce(new.raw_user_meta_data, '{}'::jsonb);
  account_name text := nullif(trim(m->>'name'), '');
  phone_number text := coalesce(m->>'phone', '');
  student_name text := nullif(trim(m->>'student_name'), '');
  student_age text := nullif(trim(m->>'student_age'), '');
  accepted boolean := m->>'privacy_version' is not distinct from '2026-11-22';
begin
  if m ?| array['name','phone','student_name','student_age','is_self','privacy_version'] then
    if not accepted or jsonb_typeof(m->'name') is distinct from 'string'
        or jsonb_typeof(m->'phone') is distinct from 'string'
        or char_length(coalesce(account_name, '')) not between 1 and 100
        or phone_number !~ '^[0-9]{8}$'
        or (m ? 'is_self' and jsonb_typeof(m->'is_self') is distinct from 'boolean')
        or (student_name is null and (student_age is not null or m->>'is_self' = 'true'))
        or (student_name is not null and (
          jsonb_typeof(m->'student_name') is distinct from 'string'
          or jsonb_typeof(m->'student_age') is distinct from 'string'
          or char_length(student_name) > 100 or char_length(coalesce(student_age, '')) not between 1 and 40
        )) then
      raise exception 'Revisá los datos del registro y la aceptación de privacidad.';
    end if;
  end if;
  insert into public.profiles (id, name, email, phone, privacy_version, privacy_accepted_at)
  values (new.id,
    coalesce(account_name, nullif(left(split_part(coalesce(new.email, ''), '@', 1), 100), ''), 'Alumno'),
    coalesce(new.email, ''), phone_number,
    case when accepted then '2026-11-22' end, case when accepted then now() end)
  on conflict (id) do nothing;
  if student_name is not null then
    insert into public.students (account_id, name, age, is_self)
    values (new.id, student_name, student_age, coalesce(m->>'is_self' = 'true', false));
  end if;
  return new;
end $$;

commit;
