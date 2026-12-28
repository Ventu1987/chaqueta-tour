-- ════════════════════════════════════════════════════════════════════
--  Chaqueta Tour · alta de jugadores nuevos desde la app
--  (al armar el torneo del año). Correr una vez en el SQL Editor.
--  Crea el jugador, su acceso con la matrícula AAG (rol jugador) y,
--  si viene, su índice AAG. Los ids nuevos arrancan en 1001 para no
--  pisarse con los de la planilla.
-- ════════════════════════════════════════════════════════════════════
begin;

create or replace function public.tour_nuevo_jugador(p jsonb)
 returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $function$
declare
  yo  int := mi_jugador();
  nom text := left(trim(regexp_replace(coalesce(p->>'nombre',''), '\s+', ' ', 'g')), 60);
  mat text := nullif(trim(coalesce(p->>'matricula','')), '');
  ix  numeric := nullif(replace(coalesce(p->>'hcp_index',''), ',', '.'), '')::numeric;
  nid int;
begin
  if yo is null then return err('Sesión vencida, volvé a entrar', '{"sesion":true}'); end if;
  if not soy_admin() then return err('Solo un administrador agrega jugadores'); end if;
  if length(nom) < 3 or position(' ' in nom) = 0 then return err('Poné nombre y apellido'); end if;
  if mat is null then return err('Poné la matrícula AAG'); end if;
  if ix is not null and (ix < -10 or ix > 54) then return err('El índice va de -10 a 54'); end if;
  if exists (select 1 from jugadores where lower(nombre) = lower(nom)) then return err('Ya hay un jugador que se llama ' || nom); end if;
  if exists (select 1 from accesos where matricula = mat) then return err('Esa matrícula ya la tiene otro jugador'); end if;

  lock table jugadores in exclusive mode;
  select greatest(coalesce(max(id), 0) + 1, 1001) into nid from jugadores;
  insert into jugadores(id, nombre, activo, actualizado) values (nid, nom, true, now());
  insert into accesos(jugador_id, matricula, rol, activo) values (nid, mat, 'jugador', true);
  if ix is not null then
    insert into hcp_aag(jugador_id, hcp, cambiado_por, actualizado) values (nid, round(ix, 1), yo, now());
  end if;
  insert into avisos(clave, n, ultimo, momento) values ('golpes', 1, 'jugador|' || nid, now())
  on conflict (clave) do update set n = avisos.n + 1, ultimo = excluded.ultimo, momento = now();
  return jsonb_build_object('ok', true, 'jugador_id', nid, 'nombre', nom);
exception when others then
  return err('No se pudo crear el jugador: ' || sqlerrm);
end $function$;
grant execute on function public.tour_nuevo_jugador(jsonb) to authenticated;

commit;
