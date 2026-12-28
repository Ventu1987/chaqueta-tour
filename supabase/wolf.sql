-- ═══════════════════════════════════════════════════════════════════
--  Chaqueta Tour · modalidad WOLF (amistosos y torneos amistosos)
--  Pegar entero en Supabase → SQL Editor → Run. Se puede correr más
--  de una vez sin problema. No toca ni borra datos existentes.
-- ═══════════════════════════════════════════════════════════════════
begin;

-- 1) reglas del Wolf de cada partida y torneo (puntos, empate, hoyos 17-18, neto o gross)
alter table partidas add column if not exists wolf jsonb;
alter table torneos  add column if not exists wolf jsonb;

-- las tablas solo aceptaban las modalidades viejas: se suma WOLF
alter table partidas drop constraint if exists partidas_modalidad_check;
alter table partidas add constraint partidas_modalidad_check
  check (modalidad in ('MATCH','P420','FOURBALL','WOLF','STABLEFORD','MEDAL','LAGUNEADA'));
alter table torneos drop constraint if exists torneos_modalidad_check;
alter table torneos add constraint torneos_modalidad_check
  check (modalidad in ('MATCH','P420','FOURBALL','WOLF','STABLEFORD','MEDAL','LAGUNEADA'));

-- 2) la elección del Wolf en cada hoyo: con quién va (SOCIO), solo (LONE) o a ciegas (BLIND)
create table if not exists wolf_hoyos (
  partida_id  text not null references partidas(id) on delete cascade,
  hoyo        smallint not null check (hoyo between 1 and 18),
  wolf        text not null,
  tipo        text not null check (tipo in ('SOCIO','LONE','BLIND')),
  socio       text,
  cargado_por integer,
  momento     timestamptz not null default now(),
  primary key (partida_id, hoyo)
);
alter table wolf_hoyos enable row level security;
drop policy if exists lee on wolf_hoyos;
create policy lee on wolf_hoyos for select using ((select mi_jugador()) is not null);

-- 3) reglas con sus valores predeterminados
create or replace function public.wolf_cfg_(p jsonb)
 returns jsonb language plpgsql immutable as $function$
declare
  o jsonb := '{"socio_gana":2,"socio_pierde":2,"lone_gana":4,"lone_pierde":1,"blind_gana":6,"blind_pierde":2,"empate":"NADA","ultimo":true,"neto":true}';
  k text; v numeric;
begin
  if jsonb_typeof(p) is distinct from 'object' then return o; end if;
  foreach k in array array['socio_gana','socio_pierde','lone_gana','lone_pierde','blind_gana','blind_pierde'] loop
    if p ? k then
      v := round(replace(p->>k, ',', '.')::numeric, 1);
      if v < 0 or v > 50 then raise exception 'Wolf: % fuera de rango', k; end if;
      o := o || jsonb_build_object(k, v);
    end if;
  end loop;
  if p->>'empate' in ('NADA','ARRASTRA') then o := o || jsonb_build_object('empate', p->>'empate'); end if;
  if jsonb_typeof(p->'ultimo') = 'boolean' then o := o || jsonb_build_object('ultimo', p->'ultimo'); end if;
  if jsonb_typeof(p->'neto')   = 'boolean' then o := o || jsonb_build_object('neto',   p->'neto');   end if;
  return o;
end $function$;

-- 4) guardar (o borrar) la elección del Wolf de un hoyo
create or replace function public.wolf_hoyo(p_partida text, p_hoyo integer, p jsonb default '{}'::jsonb)
 returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $function$
declare
  yo int := mi_jugador(); pa partidas%rowtype; refs text[];
  v_tipo text := nullif(p->>'tipo', ''); v_wolf text := nullif(p->>'wolf', ''); v_socio text := nullif(p->>'socio', '');
begin
  if yo is null then return err('Sesión vencida, volvé a entrar', '{"sesion":true}'); end if;
  select * into pa from partidas where id = p_partida;
  if not found then return err('No existe esa partida'); end if;
  if pa.modalidad <> 'WOLF' then return err('Esa partida no es Wolf'); end if;
  if pa.estado <> 'EN_JUEGO' then return err('Esa partida ya está terminada', '{"cerrado":true}'); end if;
  select array_agg(jugador_ref) into refs from partida_jugadores where partida_id = p_partida;
  if not soy_admin() and not (yo::text = any(refs)) then return err('Solo podés cargar en tu partida'); end if;
  if p_hoyo is null or p_hoyo not between 1 and 18 then return err('Hoyo inválido'); end if;
  if v_tipo is null then
    delete from wolf_hoyos where partida_id = p_partida and hoyo = p_hoyo;
  else
    if v_tipo not in ('SOCIO','LONE','BLIND') then return err('Elección del Wolf inválida'); end if;
    if v_wolf is null or not (v_wolf = any(refs)) then return err('Ese jugador no juega esta partida'); end if;
    if v_tipo = 'SOCIO' then
      if v_socio is null or not (v_socio = any(refs)) or v_socio = v_wolf then return err('Compañero del Wolf inválido'); end if;
    else
      v_socio := null;
    end if;
    insert into wolf_hoyos(partida_id, hoyo, wolf, tipo, socio, cargado_por)
    values (p_partida, p_hoyo, v_wolf, v_tipo, v_socio, yo)
    on conflict (partida_id, hoyo) do update
       set wolf = excluded.wolf, tipo = excluded.tipo, socio = excluded.socio, cargado_por = excluded.cargado_por, momento = now();
  end if;
  insert into avisos(clave, n, ultimo, momento) values ('golpes', 1, p_partida || '|wolf', now())
  on conflict (clave) do update set n = avisos.n + 1, ultimo = excluded.ultimo, momento = now();
  return jsonb_build_object('ok', true);
end $function$;
grant execute on function public.wolf_hoyo(text, integer, jsonb) to authenticated;

-- 5) los datos de la partida ahora traen también las elecciones del Wolf
create or replace function public.datos_partida_(p_partida text)
 returns jsonb language sql stable security definer set search_path to 'public', 'pg_temp' as $function$
  select (to_jsonb(p) - 'id') || jsonb_build_object(
    'partida_id', p.id,
    'jugadores', coalesce((select jsonb_agg(jsonb_build_object('id', j.jugador_ref, 'lado', j.lado, 'hcp', j.hcp,
                     'g', (select jsonb_agg(gx.golpes order by hs.h)
                             from generate_series(1, 18) hs(h)
                             left join golpes gx on gx.partida_id = p.id and gx.jugador_ref = j.jugador_ref and gx.hoyo = hs.h)) order by j.orden)
                             from partida_jugadores j where j.partida_id = p.id), '[]'),
    'cancha', (select jsonb_build_object('id', k.id, 'nombre', k.nombre, 'recorrido', k.recorrido, 'par', k.par, 'idx', k.idx)
                 from canchas k where k.id = p.cancha_id),
    'premios', coalesce((select jsonb_agg(jsonb_build_object('tipo', r.tipo, 'j', r.jugador_ref, 'momento', r.momento) order by r.momento)
                           from premios r where r.partida_id = p.id
                              or (p.torneo_id is not null and r.partida_id in (select x.id from partidas x where x.torneo_id = p.torneo_id))), '[]'),
    'wolf_hoyos', coalesce((select jsonb_agg(jsonb_build_object('h', w.hoyo, 'wolf', w.wolf, 'tipo', w.tipo, 'socio', w.socio) order by w.hoyo)
                              from wolf_hoyos w where w.partida_id = p.id), '[]'))
  from partidas p where p.id = p_partida
$function$;

-- 6) crear partida: acepta WOLF (4 jugadores; el orden es el de salida en el hoyo 1)
create or replace function public.crear_partida(p jsonb)
 returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $function$
declare
  yo int := mi_jugador(); v_id text; cupo int; jug jsonb; n int; i int := 0; refs text[] := '{}'; r text; lado text;
begin
  if yo is null then return err('Sesión vencida, volvé a entrar', '{"sesion":true}'); end if;
  cupo := case p->>'modalidad' when 'MATCH' then 2 when 'P420' then 3 when 'FOURBALL' then 4 when 'WOLF' then 4 when 'STABLEFORD' then 0 when 'MEDAL' then 0 end;
  if cupo is null then return err('Modalidad desconocida'); end if;
  jug := p->'jugadores';
  n := coalesce(jsonb_array_length(jug), 0);
  if cupo = 0 then
    if n not between 2 and 4 then return err('Esa modalidad es de 2 a 4 jugadores'); end if;
  elsif n <> cupo then return err('Esa modalidad necesita ' || cupo || ' jugadores y llegaron ' || n); end if;
  for i in 0 .. n - 1 loop
    r := coalesce(jug->i->>'jugador_id', 'INV:' || lower(trim(jug->i->>'invitado')));
    if r = any(refs) then return err('Hay un jugador repetido (si son dos invitados con el mismo nombre, agregales una inicial)'); end if;
    refs := refs || r;
  end loop;
  if p->>'modalidad' = 'FOURBALL' and (
       (select count(*) from jsonb_array_elements(jug) e where e->>'lado' = 'A') <> 2 or
       (select count(*) from jsonb_array_elements(jug) e where e->>'lado' = 'B') <> 2) then
    return err('El fourball necesita dos parejas');
  end if;
  if not (yo::text = any(refs)) and not soy_admin() then return err('Tenés que estar entre los jugadores de la partida'); end if;
  if not exists (select 1 from canchas where id = (p->>'cancha_id')::int) then return err('Elegí una cancha'); end if;

  insert into partidas(creador, dia, cancha_id, modalidad, hcp_modo, porcentaje, p_bola, p_suma, desempate, ld_hoyo, ba_hoyo, wolf)
  values (yo, coalesce(nullif(p->>'dia','')::date, current_date), (p->>'cancha_id')::int, p->>'modalidad',
          coalesce(nullif(p->>'hcp_modo',''), 'DIFERENCIA'),
          coalesce(nullif(replace(p->>'porcentaje', ',', '.'), '')::numeric, 100),
          coalesce(nullif(replace(p->>'p_bola', ',', '.'), '')::numeric, 1),
          coalesce(nullif(replace(p->>'p_suma', ',', '.'), '')::numeric, 0),
          coalesce((p->>'desempate')::boolean, false), nullif(p->>'ld_hoyo','')::smallint, nullif(p->>'ba_hoyo','')::smallint,
          case when p->>'modalidad' = 'WOLF' then wolf_cfg_(p->'wolf') end)
  returning id into v_id;
  for i in 0 .. n - 1 loop
    lado := coalesce(nullif(jug->i->>'lado', ''), (i + 1)::text);
    insert into partida_jugadores(partida_id, jugador_id, invitado, lado, hcp, orden)
    values (v_id, (jug->i->>'jugador_id')::int, nullif(trim(jug->i->>'invitado'), ''), lado,
            coalesce(nullif(replace(jug->i->>'hcp', ',', '.'), '')::numeric,
                     (select hcp from hcp_base where jugador_id = (jug->i->>'jugador_id')::int), 0),
            i + 1);
  end loop;
  return jsonb_build_object('ok', true, 'partida_id', v_id);
exception when others then
  return err('No se pudo crear la partida: revisá jugadores, handicaps (de -10 a 54) y porcentaje');
end $function$;

-- 7) crear torneo: acepta WOLF (líneas de 4)
create or replace function public.crear_torneo(p jsonb)
 returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $function$
declare
  yo int := mi_jugador(); v_id text; pid text; md text := p->>'modalidad'; lin jsonb; i int; k int; n int; cupo int;
  refs text[] := '{}'; r text; esta boolean := false; lado text;
  nom text := case md when 'MATCH' then 'el match' when 'P420' then 'el 4-2-0' when 'FOURBALL' then 'el fourball' when 'WOLF' then 'el wolf' else '' end;
begin
  if yo is null then return err('Sesión vencida, volvé a entrar', '{"sesion":true}'); end if;
  if md is null or md not in ('MATCH','P420','FOURBALL','WOLF','STABLEFORD','MEDAL','LAGUNEADA') then return err('Elegí la modalidad'); end if;
  if jsonb_typeof(p->'lineas') is distinct from 'array' or jsonb_array_length(p->'lineas') < 1 then return err('Agregá al menos una línea'); end if;
  if not exists (select 1 from canchas where id = (p->>'cancha_id')::int) then return err('Elegí una cancha'); end if;
  cupo := case md when 'MATCH' then 2 when 'P420' then 3 when 'FOURBALL' then 4 when 'WOLF' then 4 else 0 end;
  for i in 0 .. jsonb_array_length(p->'lineas') - 1 loop
    lin := p->'lineas'->i; n := coalesce(jsonb_array_length(lin), 0);
    if cupo > 0 and n <> cupo then return err('Línea ' || (i + 1) || ': ' || nom || ' necesita ' || cupo || ' jugadores'); end if;
    if cupo = 0 and n not between 1 and 4 then return err('Línea ' || (i + 1) || ': tiene que tener de 1 a 4 jugadores'); end if;
    for k in 0 .. n - 1 loop
      r := coalesce(lin->k->>'jugador_id', 'INV:' || lower(trim(lin->k->>'invitado')));
      if r = any(refs) then return err('Hay un jugador repetido (si son dos invitados con el mismo nombre, agregales una inicial)'); end if;
      refs := refs || r;
      if (lin->k->>'jugador_id')::int = yo then esta := true; end if;
    end loop;
  end loop;
  if not esta and not soy_admin() then return err('Tenés que estar en alguna de las líneas'); end if;

  insert into torneos(nombre, creador, dia, cancha_id, modalidad, bolas, conteo, hcp_modo, porcentaje, p_bola, p_suma, desempate, ld_hoyo, ba_hoyo, wolf)
  values (left(trim(coalesce(p->>'nombre','')), 60), yo, coalesce(nullif(p->>'dia','')::date, current_date), (p->>'cancha_id')::int, md,
          case when md = 'LAGUNEADA' then coalesce(nullif(p->>'bolas','')::smallint, 0) end,
          case when md = 'LAGUNEADA' then coalesce(nullif(p->>'conteo',''), 'MEDAL') end,
          coalesce(nullif(p->>'hcp_modo',''), 'COMPLETO'),
          coalesce(nullif(replace(p->>'porcentaje', ',', '.'), '')::numeric, 100),
          coalesce(nullif(replace(p->>'p_bola', ',', '.'), '')::numeric, 1),
          coalesce(nullif(replace(p->>'p_suma', ',', '.'), '')::numeric, 0),
          coalesce((p->>'desempate')::boolean, false), nullif(p->>'ld_hoyo','')::smallint, nullif(p->>'ba_hoyo','')::smallint,
          case when md = 'WOLF' then wolf_cfg_(p->'wolf') end)
  returning id into v_id;

  for i in 0 .. jsonb_array_length(p->'lineas') - 1 loop
    lin := p->'lineas'->i;
    insert into partidas(creador, dia, cancha_id, modalidad, hcp_modo, porcentaje, p_bola, p_suma, desempate, ld_hoyo, ba_hoyo, torneo_id, linea, bolas, conteo, wolf)
    select creador, dia, cancha_id, modalidad, hcp_modo, porcentaje, p_bola, p_suma, desempate, ld_hoyo, ba_hoyo, id, i + 1, bolas, conteo, wolf
      from torneos where id = v_id
    returning id into pid;
    for k in 0 .. jsonb_array_length(lin) - 1 loop
      lado := case when md = 'FOURBALL' then (case when k < 2 then 'A' else 'B' end) else (k + 1)::text end;
      insert into partida_jugadores(partida_id, jugador_id, invitado, lado, hcp, orden)
      values (pid, (lin->k->>'jugador_id')::int, nullif(trim(lin->k->>'invitado'), ''), lado,
              coalesce(nullif(replace(lin->k->>'hcp', ',', '.'), '')::numeric,
                       (select hcp from hcp_base where jugador_id = (lin->k->>'jugador_id')::int), 0),
              k + 1);
    end loop;
  end loop;
  return jsonb_build_object('ok', true, 'torneo_id', v_id);
exception when others then
  return err('No se pudo crear el torneo: revisá las líneas, los handicaps (de -10 a 54) y el porcentaje');
end $function$;

-- 8) corregir durante el juego: handicaps, porcentaje y, en el Wolf, también las reglas
create or replace function public.hcp_partida(p_partida text, p jsonb)
 returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $function$
declare yo int := mi_jugador(); pa partidas%rowtype; k text;
begin
  if yo is null then return err('Sesión vencida, volvé a entrar', '{"sesion":true}'); end if;
  select * into pa from partidas where id = p_partida for update;
  if not found then return err('No existe esa partida'); end if;
  if pa.estado <> 'EN_JUEGO' then return err('La partida ya está terminada', '{"cerrado":true}'); end if;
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
