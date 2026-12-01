alter table public.products add column if not exists photo_path text;

-- Las fotos comerciales se sirven por URL pública. Solo el personal las administra.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('fotos-productos', 'fotos-productos', true, 1048576, array['image/webp', 'image/jpeg'])
on conflict (id) do update set public = excluded.public,
  file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists "personal carga fotos de productos" on storage.objects;
create policy "personal carga fotos de productos" on storage.objects for insert to authenticated
  with check (bucket_id = 'fotos-productos' and (select public.is_profe())
    and name ~ '^[a-z0-9-]+/[0-9a-f-]{36}\.(webp|jpg)$'
    and exists (select 1 from public.products p where p.id = split_part(name, '/', 1)));

drop policy if exists "personal administra fotos de productos" on storage.objects;
create policy "personal administra fotos de productos" on storage.objects for select to authenticated
  using (bucket_id = 'fotos-productos' and (select public.is_profe()));

drop policy if exists "personal borra fotos de productos sin uso" on storage.objects;
create policy "personal borra fotos de productos sin uso" on storage.objects for delete to authenticated
  using (bucket_id = 'fotos-productos' and (select public.is_profe())
    and not exists (select 1 from public.products p where p.photo_path = name));

create or replace function public.admin_set_product_photo(p_product text, p_photo text, p_previous text)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not public.is_profe() then raise exception 'Esta acción es solo para profesora o soporte.'; end if;
  if p_photo is not null and (
    split_part(p_photo, '/', 1) is distinct from p_product
    or p_photo !~ '^[a-z0-9-]+/[0-9a-f-]{36}\.(webp|jpg)$'
  ) then
    raise exception 'La foto no corresponde a este producto.';
  end if;

  if p_photo is not null then
    perform 1 from storage.objects
    where bucket_id = 'fotos-productos' and name = p_photo for update;
    if not found then raise exception 'No se encontró la foto en Storage. Intentá subirla de nuevo.'; end if;
  end if;

  update public.products set photo_path = p_photo, updated_at = now()
  where id = p_product and (photo_path is not distinct from p_previous or photo_path is not distinct from p_photo);
  if not found then raise exception 'La foto cambió. Volvé a consultar el producto antes de actualizarla.'; end if;
end $$;

revoke execute on function public.admin_set_product_photo(text, text, text) from public, anon;
grant execute on function public.admin_set_product_photo(text, text, text) to authenticated;
