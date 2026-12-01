begin;

alter table public.profiles
  drop constraint if exists profiles_role_check,
  add constraint profiles_role_check check (role in ('alumno', 'profe', 'soporte'));

-- Las políticas y funciones existentes usan este nombre para el acceso al panel.
create or replace function public.is_profe() returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (
    select 1 from public.profiles where id = auth.uid() and role in ('profe', 'soporte')
  );
$$;

commit;
