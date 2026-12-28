-- ═══════════════════════════════════════════════════════════════════
--  Chaqueta Tour · FECHA DEL CHAQUETA (el torneo del año, cargado en la app)
--  Pegar entero en Supabase → SQL Editor → Run. Se puede correr más
--  de una vez sin problema. No toca ni borra datos existentes.
--
--  Cada temporada guarda sus reglas (puntos, tope de handicap, finales,
--  Pre Ryder). Cada fecha se juega como un torneo MEDAL con líneas (así se
--  usa la misma carga de golpes de siempre) y al cerrarla el admin guarda
--  los resultados: de ahí salen las estadísticas desde esa temporada.
-- ═══════════════════════════════════════════════════════════════════
begin;

-- 1) el torneo de cada año y sus reglas
create table if not exists tour_temporadas (
  temporada   integer primary key check (temporada between 2020 and 2100),
  nombre      text not null default '',
  reglas      jsonb not null,
  creado_por  integer,
  creado      timestamptz not null default now(),
  actualizado timestamptz not null default now()
);

-- 2) las fechas: cada una apunta al torneo (MEDAL por líneas) donde se cargan los golpes
create table if not exists tour_fechas (
  id         text primary key,                                  -- ej. 2027-F1
  temporada  integer not null references tour_temporadas(temporada) on delete cascade,
  numero     smallint not null check (numero between 1 and 30),
  dia        date,
  cancha_id  integer not null references canchas(id),
  final      boolean not null default false,                    -- reparte la tabla de puntos de la final
  torneo_id  text references torneos(id) on delete set null,
  estado     text not null default 'EN_JUEGO' check (estado in ('EN_JUEGO','CERRADA')),
  creado     timestamptz not null default now(),
  cerrada    timestamptz,
  unique (temporada, numero)
);

-- 3) los convocados de cada fecha: los que juegan y los que no (para los puntos de ausente y la Pre Ryder)
create table if not exists tour_inscriptos (
  fecha_id   text not null references tour_fechas(id) on delete cascade,
  jugador_id integer not null,
  equipo     text check (equipo in ('bags','resto')),
  hcp_index  numeric(4,1),
  hcp        numeric(4,1) not null,
  juega      boolean not null default true,
  orden      smallint,                 -- puesto en el ranking de su equipo (los cruces de la Pre Ryder)
  primary key (fecha_id, jugador_id)
);

-- 4) los resultados oficiales de cada fecha (los guarda el admin al cerrarla)
create table if not exists tour_resultados (
  fecha_id   text not null references tour_fechas(id) on delete cascade,
  jugador_id integer not null,
  estado     text not null check (estado in ('JUGO','AUSENTE','ABANDONO','WO')),
  hcp        numeric(4,1),
  gross      smallint,
  neto       numeric(5,1),
  tarjeta    smallint[],
  pts_medal  numeric(5,2) not null default 0,
  ld         boolean not null default false,
  ba         boolean not null default false,
  h1         boolean not null default false,
  pts_bonus  numeric(5,2) not null default 0,
  sancion    numeric(5,2) not null default 0,
  pts_total  numeric(5,2) not null default 0,
  obs        text not null default '',
  primary key (fecha_id, jugador_id)
);

-- 5) la Pre Ryder de cada fecha (si la temporada la juega)
create table if not exists tour_ryder (
  fecha_id   text not null references tour_fechas(id) on delete cascade,
  puesto     smallint not null,
  bags_id    integer,
  resto_id   integer,
  pts_bags   numeric(4,1) not null default 0,
  pts_resto  numeric(4,1) not null default 0,
  definicion text not null check (definicion in ('PARTIDO','EMPATE','ABANDONO','AUSENCIA','DOBLE_AUSENCIA')),
  primary key (fecha_id, puesto)
);

-- se leen con sesión iniciada; se escriben solo por las funciones de abajo
alter table tour_temporadas enable row level security;
alter table tour_fechas     enable row level security;
alter table tour_inscriptos enable row level security;
alter table tour_resultados enable row level security;
alter table tour_ryder      enable row level security;
drop policy if exists lee on tour_temporadas; create policy lee on tour_temporadas for select using ((select mi_jugador()) is not null);
drop policy if exists lee on tour_fechas;     create policy lee on tour_fechas     for select using ((select mi_jugador()) is not null);
drop policy if exists lee on tour_inscriptos; create policy lee on tour_inscriptos for select using ((select mi_jugador()) is not null);
drop policy if exists lee on tour_resultados; create policy lee on tour_resultados for select using ((select mi_jugador()) is not null);
drop policy if exists lee on tour_ryder;      create policy lee on tour_ryder      for select using ((select mi_jugador()) is not null);

-- 6) todo lo del Tour en una sola lectura (temporadas, fechas, convocados, resultados, Pre Ryder y equipos)
create or replace function public.tour_datos()
 returns jsonb language plpgsql stable security definer set search_path to 'public', 'pg_temp' as $function$
begin
  if mi_jugador() is null then return err('Sesión vencida, volvé a entrar', '{"sesion":true}'); end if;
  return jsonb_build_object('ok', true,
    'temporadas', coalesce((select jsonb_agg(to_jsonb(t) order by t.temporada) from tour_temporadas t), '[]'),
    'fechas',     coalesce((select jsonb_agg(to_jsonb(f) order by f.temporada, f.numero) from tour_fechas f), '[]'),
    'inscriptos', coalesce((select jsonb_agg(to_jsonb(i)) from tour_inscriptos i), '[]'),
    'resultados', coalesce((select jsonb_agg(to_jsonb(r)) from tour_resultados r), '[]'),
    'ryder',      coalesce((select jsonb_agg(to_jsonb(y) order by y.fecha_id, y.puesto) from tour_ryder y), '[]'),
    'equipos',    coalesce((select jsonb_agg(jsonb_build_object('temporada', e.temporada, 'jugador_id', e.jugador_id, 'equipo', e.equipo))
                              from equipos e where e.temporada in (select temporada from tour_temporadas)), '[]'),
    'jugadores',  coalesce((select jsonb_agg(jsonb_build_object('id', j.id, 'nombre', j.nombre, 'activo', j.activo)) from jugadores j), '[]'),
    'canchas',    coalesce((select jsonb_agg(jsonb_build_object('id', k.id, 'nombre', k.nombre, 'recorrido', k.recorrido, 'par', k.par, 'idx', k.idx))
                              from canchas k where k.id in (select cancha_id from tour_fechas)), '[]'));
end $function$;
grant execute on function public.tour_datos() to authenticated;

-- 7) crear o cambiar el torneo del año (reglas y equipos). Solo admin.
create or replace function public.tour_temporada(p jsonb)
 returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $function$
declare yo int := mi_jugador(); t int := nullif(p->>'temporada','')::int; k text;
begin
  if yo is null then return err('Sesión vencida, volvé a entrar', '{"sesion":true}'); end if;
  if not soy_admin() then return err('Solo un administrador arma el torneo'); end if;
  if t is null or t not between 2020 and 2100 then return err('Año inválido'); end if;
  if jsonb_typeof(p->'reglas') is distinct from 'object' then return err('Faltan las reglas'); end if;
  insert into tour_temporadas(temporada, nombre, reglas, creado_por)
  values (t, left(trim(coalesce(p->>'nombre','')), 80), p->'reglas', yo)
  on conflict (temporada) do update set nombre = excluded.nombre, reglas = excluded.reglas, actualizado = now();
  if jsonb_typeof(p->'equipos') = 'object' then
    delete from equipos where temporada = t;
    for k in select jsonb_object_keys(p->'equipos') loop
      if p->'equipos'->>k in ('bags','resto') then
        insert into equipos(temporada, jugador_id, equipo) values (t, k::int, p->'equipos'->>k);
      end if;
    end loop;
  end if;
  insert into avisos(clave, n, ultimo, momento) values ('golpes', 1, 'tour|' || t, now())
  on conflict (clave) do update set n = avisos.n + 1, ultimo = excluded.ultimo, momento = now();
  return jsonb_build_object('ok', true, 'temporada', t);
exception when others then
  return err('No se pudo guardar el torneo: revisá las reglas y los equipos');
end $function$;
grant execute on function public.tour_temporada(jsonb) to authenticated;

-- 8) armar una fecha: crea el torneo MEDAL con sus líneas y guarda los convocados. Solo admin.
create or replace function public.tour_crear_fecha(p jsonb)
 returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $function$
declare
  yo int := mi_jugador(); t int := nullif(p->>'temporada','')::int; n int := nullif(p->>'numero','')::int;
  v_id text; r jsonb; it jsonb;
begin
  if yo is null then return err('Sesión vencida, volvé a entrar', '{"sesion":true}'); end if;
  if not soy_admin() then return err('Solo un administrador arma las fechas'); end if;
  if not exists (select 1 from tour_temporadas where temporada = t) then return err('Primero creá el torneo del año'); end if;
  if n is null or n not between 1 and 30 then return err('Número de fecha inválido'); end if;
  v_id := t || '-F' || n;
  if exists (select 1 from tour_fechas where id = v_id) then return err('La fecha ' || n || ' ya existe'); end if;
  if jsonb_typeof(p->'inscriptos') is distinct from 'array' then return err('Faltan los jugadores'); end if;

  r := crear_torneo(jsonb_build_object(
         'nombre', 'Fecha ' || n || ' del Chaqueta', 'modalidad', 'MEDAL', 'cancha_id', p->'cancha_id', 'dia', coalesce(p->>'dia',''),
         'hcp_modo', 'COMPLETO', 'porcentaje', 100, 'ld_hoyo', coalesce(p->>'ld_hoyo',''), 'ba_hoyo', coalesce(p->>'ba_hoyo',''),
         'lineas', p->'lineas'));
  if not coalesce((r->>'ok')::boolean, false) then return r; end if;

  insert into tour_fechas(id, temporada, numero, dia, cancha_id, final, torneo_id)
  values (v_id, t, n, nullif(p->>'dia','')::date, (p->>'cancha_id')::int, coalesce((p->>'final')::boolean, false), r->>'torneo_id');
  for it in select * from jsonb_array_elements(p->'inscriptos') loop
    insert into tour_inscriptos(fecha_id, jugador_id, equipo, hcp_index, hcp, juega, orden)
    values (v_id, (it->>'jugador_id')::int, nullif(it->>'equipo',''),
            nullif(replace(it->>'hcp_index', ',', '.'), '')::numeric,
            coalesce(nullif(replace(it->>'hcp', ',', '.'), '')::numeric, 0),
            coalesce((it->>'juega')::boolean, true), nullif(it->>'orden','')::smallint);
  end loop;
  return jsonb_build_object('ok', true, 'fecha_id', v_id, 'torneo_id', r->>'torneo_id');
exception when others then
  return err('No se pudo armar la fecha: revisá las líneas (de 1 a 4 jugadores), los handicaps y que nadie esté repetido');
end $function$;
grant execute on function public.tour_crear_fecha(jsonb) to authenticated;

-- 9) cerrar la fecha: guarda los resultados y la Pre Ryder que calculó la app y cierra el torneo. Solo admin.
create or replace function public.tour_cerrar_fecha(p_fecha text, p jsonb)
 returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $function$
declare yo int := mi_jugador(); f tour_fechas%rowtype; it jsonb;
begin
  if yo is null then return err('Sesión vencida, volvé a entrar', '{"sesion":true}'); end if;
  if not soy_admin() then return err('Solo un administrador cierra la fecha'); end if;
  select * into f from tour_fechas where id = p_fecha for update;
  if not found then return err('No existe esa fecha'); end if;
  if jsonb_typeof(p->'resultados') is distinct from 'array' or jsonb_array_length(p->'resultados') = 0 then return err('No hay resultados para guardar'); end if;

  delete from tour_resultados where fecha_id = p_fecha;
  delete from tour_ryder where fecha_id = p_fecha;
  for it in select * from jsonb_array_elements(p->'resultados') loop
    insert into tour_resultados(fecha_id, jugador_id, estado, hcp, gross, neto, tarjeta, pts_medal, ld, ba, h1, pts_bonus, sancion, pts_total, obs)
    values (p_fecha, (it->>'jugador_id')::int, it->>'estado', nullif(it->>'hcp','')::numeric,
            nullif(it->>'gross','')::smallint, nullif(it->>'neto','')::numeric,
            case when jsonb_typeof(it->'tarjeta') = 'array' then array(select nullif(x,'null')::smallint from jsonb_array_elements_text(it->'tarjeta') x) end,
            coalesce((it->>'pts_medal')::numeric, 0), coalesce((it->>'ld')::boolean, false), coalesce((it->>'ba')::boolean, false),
            coalesce((it->>'h1')::boolean, false), coalesce((it->>'pts_bonus')::numeric, 0), coalesce((it->>'sancion')::numeric, 0),
            coalesce((it->>'pts_total')::numeric, 0), left(coalesce(it->>'obs',''), 200));
  end loop;
  if jsonb_typeof(p->'ryder') = 'array' then
    for it in select * from jsonb_array_elements(p->'ryder') loop
      insert into tour_ryder(fecha_id, puesto, bags_id, resto_id, pts_bags, pts_resto, definicion)
      values (p_fecha, (it->>'puesto')::smallint, nullif(it->>'bags_id','')::int, nullif(it->>'resto_id','')::int,
              coalesce((it->>'pts_bags')::numeric, 0), coalesce((it->>'pts_resto')::numeric, 0), it->>'definicion');
    end loop;
  end if;
  update tour_fechas set estado = 'CERRADA', cerrada = now() where id = p_fecha;
  if f.torneo_id is not null then
    update partidas set estado = 'CERRADA', cerrado = now() where torneo_id = f.torneo_id and estado = 'EN_JUEGO';
    update torneos set estado = 'CERRADO', cerrado = now() where id = f.torneo_id;
  end if;
  insert into avisos(clave, n, ultimo, momento) values ('golpes', 1, p_fecha || '|cierre', now())
  on conflict (clave) do update set n = avisos.n + 1, ultimo = excluded.ultimo, momento = now();
  return jsonb_build_object('ok', true);
exception when others then
  return err('No se pudieron guardar los resultados: revisá los estados y los puntos');
end $function$;
grant execute on function public.tour_cerrar_fecha(text, jsonb) to authenticated;

-- 10) reabrir una fecha cerrada (para corregir): borra los resultados guardados y vuelve a abrir la carga. Solo admin.
create or replace function public.tour_reabrir_fecha(p_fecha text)
 returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $function$
declare yo int := mi_jugador(); f tour_fechas%rowtype;
begin
  if yo is null then return err('Sesión vencida, volvé a entrar', '{"sesion":true}'); end if;
  if not soy_admin() then return err('Solo un administrador reabre la fecha'); end if;
  select * into f from tour_fechas where id = p_fecha for update;
  if not found then return err('No existe esa fecha'); end if;
  delete from tour_resultados where fecha_id = p_fecha;
  delete from tour_ryder where fecha_id = p_fecha;
  update tour_fechas set estado = 'EN_JUEGO', cerrada = null where id = p_fecha;
  if f.torneo_id is not null then
    update partidas set estado = 'EN_JUEGO', cerrado = null where torneo_id = f.torneo_id;
    update torneos set estado = 'EN_JUEGO', cerrado = null where id = f.torneo_id;
  end if;
  insert into avisos(clave, n, ultimo, momento) values ('golpes', 1, p_fecha || '|reabre', now())
  on conflict (clave) do update set n = avisos.n + 1, ultimo = excluded.ultimo, momento = now();
  return jsonb_build_object('ok', true);
end $function$;
grant execute on function public.tour_reabrir_fecha(text) to authenticated;

-- 11) borrar una fecha (con su torneo, golpes y resultados). Solo admin.
create or replace function public.tour_borrar_fecha(p_fecha text)
 returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $function$
declare yo int := mi_jugador(); f tour_fechas%rowtype;
begin
  if yo is null then return err('Sesión vencida, volvé a entrar', '{"sesion":true}'); end if;
  if not soy_admin() then return err('Solo un administrador borra fechas'); end if;
  select * into f from tour_fechas where id = p_fecha;
  if not found then return jsonb_build_object('ok', true, 'ya', true); end if;
  delete from tour_fechas where id = p_fecha;
  if f.torneo_id is not null then delete from torneos where id = f.torneo_id; end if;
  insert into avisos(clave, n, ultimo, momento) values ('golpes', 1, p_fecha || '|borra', now())
  on conflict (clave) do update set n = avisos.n + 1, ultimo = excluded.ultimo, momento = now();
  return jsonb_build_object('ok', true);
end $function$;
grant execute on function public.tour_borrar_fecha(text) to authenticated;

-- 12) el torneo de una fecha del Chaqueta lo terminan o lo borran solo los admin (no los que juegan)
create or replace function public.cerrar_torneo(p_torneo text)
 returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $function$
declare yo int := mi_jugador(); t torneos%rowtype;
begin
  if yo is null then return err('Sesión vencida, volvé a entrar', '{"sesion":true}'); end if;
  select * into t from torneos where id = p_torneo for update;
  if not found then return err('No existe ese torneo'); end if;
  if exists (select 1 from tour_fechas where torneo_id = p_torneo) and not soy_admin() then
    return err('La fecha del Chaqueta la cierra un administrador');
  end if;
  if t.creador <> yo and not soy_admin() and not exists (
       select 1 from partida_jugadores j join partidas x on x.id = j.partida_id where x.torneo_id = p_torneo and j.jugador_id = yo) then
    return err('Solo lo puede terminar alguien que juega');
  end if;
  if t.estado = 'CERRADO' then return jsonb_build_object('ok', true, 'ya', true); end if;
  update partidas set estado = 'CERRADA', cerrado = now() where torneo_id = p_torneo and estado = 'EN_JUEGO';
  update torneos set estado = 'CERRADO', cerrado = now() where id = p_torneo;
  insert into avisos(clave, n, ultimo, momento) values ('golpes', 1, p_torneo || '|cierre', now())
  on conflict (clave) do update set n = avisos.n + 1, ultimo = excluded.ultimo, momento = now();
  return jsonb_build_object('ok', true);
end $function$;

-- 13) en las líneas de una fecha del Chaqueta, el handicap lo cambia solo un admin
create or replace function public.hcp_partida(p_partida text, p jsonb)
 returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $function$
declare yo int := mi_jugador(); pa partidas%rowtype; k text;
begin
  if yo is null then return err('Sesión vencida, volvé a entrar', '{"sesion":true}'); end if;
  select * into pa from partidas where id = p_partida for update;
  if not found then return err('No existe esa partida'); end if;
  if pa.estado <> 'EN_JUEGO' then return err('La partida ya está terminada', '{"cerrado":true}'); end if;
  if pa.torneo_id is not null and exists (select 1 from tour_fechas where torneo_id = pa.torneo_id) and not soy_admin() then
    return err('En la fecha del Chaqueta los handicaps los corrige un administrador');
  end if;
  if not soy_admin() and not exists (select 1 from partida_jugadores where partida_id = p_partida and jugador_id = yo) then
    return err('Solo los que juegan pueden cambiar los handicaps');
  end if;
  for k in select jsonb_object_keys(coalesce(p->'hcps', '{}'::jsonb)) loop
    update partida_jugadores set hcp = round(replace(p->'hcps'->>k, ',', '.')::numeric, 1)
     where partida_id = p_partida and jugador_ref = k;
    if not found then return err('Ese jugador no está en la partida'); end if;
  end loop;
  update partidas set
    porcentaje = coalesce(nullif(replace(p->>'porcentaje', ',', '.'), '')::numeric, porcentaje),
    hcp_modo   = coalesce(nullif(p->>'hcp_modo', ''), hcp_modo),
    wolf       = case when pa.modalidad = 'WOLF' and jsonb_typeof(p->'wolf') = 'object'
                      then wolf_cfg_(coalesce(wolf, '{}'::jsonb) || (p->'wolf')) else wolf end
  where id = p_partida;
  insert into avisos(clave, n, ultimo, momento) values ('golpes', 1, p_partida || '|hcp', now())
  on conflict (clave) do update set n = avisos.n + 1, ultimo = excluded.ultimo, momento = now();
  return jsonb_build_object('ok', true);
exception when others then
  return err('Handicap fuera de rango (de -10 a 54), porcentaje inválido (de 1 a 100) o puntos del Wolf inválidos (de 0 a 50)');
end $function$;

commit;
