-- ════════════════════════════════════════════════════════════════════
--  Chaqueta Tour · fotos de los jugadores subidas desde la app
--  Correr una vez en el SQL Editor de Supabase.
--  · bucket público "fotos" (cada foto es <jugador_id>.jpg)
--  · la sube un administrador, o el jugador la suya
--  · la tabla fotos guarda la versión, para que los teléfonos no
--    sigan mostrando la vieja que tienen guardada
-- ════════════════════════════════════════════════════════════════════
begin;

insert into storage.buckets(id, name, public, file_size_limit, allowed_mime_types)
values ('fotos', 'fotos', true, 2097152, array['image/jpeg'])
on conflict (id) do update set public = true, file_size_limit = 2097152, allowed_mime_types = array['image/jpeg'];

-- quién puede subir o reemplazar una foto: un admin, o el propio jugador la suya
drop policy if exists "fotos sube" on storage.objects;
create policy "fotos sube" on storage.objects for insert to authenticated
  with check (bucket_id = 'fotos' and (public.soy_admin() or name = public.mi_jugador()::text || '.jpg'));
drop policy if exists "fotos cambia" on storage.objects;
create policy "fotos cambia" on storage.objects for update to authenticated
  using (bucket_id = 'fotos' and (public.soy_admin() or name = public.mi_jugador()::text || '.jpg'))
  with check (bucket_id = 'fotos' and (public.soy_admin() or name = public.mi_jugador()::text || '.jpg'));
drop policy if exists "fotos lee" on storage.objects;
create policy "fotos lee" on storage.objects for select to authenticated
  using (bucket_id = 'fotos');

create table if not exists fotos (
  jugador_id  integer primary key,
  version     integer not null default 1,
  cambiado_por integer,
  actualizado timestamptz not null default now()
);
alter table fotos enable row level security;
drop policy if exists lee on fotos; create policy lee on fotos for select using ((select mi_jugador()) is not null);

-- las fotos subidas (jugador y versión)
create or replace function public.fotos_lista()
 returns jsonb language plpgsql stable security definer set search_path to 'public', 'pg_temp' as $function$
begin
  if mi_jugador() is null then return err('Sesión vencida, volvé a entrar', '{"sesion":true}'); end if;
  return jsonb_build_object('ok', true, 'fotos',
    coalesce((select jsonb_agg(jsonb_build_object('jugador_id', jugador_id, 'version', version)) from fotos), '[]'));
end $function$;
grant execute on function public.fotos_lista() to authenticated;

-- después de subir el archivo: sube la versión y avisa a los demás teléfonos
create or replace function public.fijar_foto(p_jugador integer)
 returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $function$
declare yo int := mi_jugador(); v int;
begin
  if yo is null then return err('Sesión vencida, volvé a entrar', '{"sesion":true}'); end if;
  if not soy_admin() and p_jugador <> yo then return err('Solo podés cambiar tu foto'); end if;
  if not exists (select 1 from jugadores where id = p_jugador) then return err('No existe ese jugador'); end if;
  insert into fotos(jugador_id, version, cambiado_por, actualizado) values (p_jugador, 1, yo, now())
  on conflict (jugador_id) do update set version = fotos.version + 1, cambiado_por = yo, actualizado = now()
  returning version into v;
  insert into avisos(clave, n, ultimo, momento) values ('golpes', 1, 'foto|' || p_jugador, now())
  on conflict (clave) do update set n = avisos.n + 1, ultimo = excluded.ultimo, momento = now();
  return jsonb_build_object('ok', true, 'version', v);
end $function$;
grant execute on function public.fijar_foto(integer) to authenticated;

commit;
