-- Reserva de lugar en clases.
-- · El admin marca en un evento "Reservar lugar" y pone el cupo (lugares por clase).
-- · El arquero (o su tutor/a) reserva para un día; se puede reservar cualquier fecha futura.
-- · Si la clase está llena, queda en lista de espera; si alguien cancela, sube el primero de la espera y le avisa.
-- · Se puede cancelar hasta que empieza la clase. Admins y entrenadores/as anotan o sacan a cualquiera.
-- · Con reserva, "Vine" solo lo marca quien tenía lugar (el profe igual puede anotar a cualquiera en la lista).
-- El orden es por hora de reserva: los primeros "cupo" tienen lugar; el resto, en espera.

alter table public.eventos
  add column if not exists reserva boolean not null default false,
  add column if not exists cupo smallint check (cupo is null or cupo between 1 and 500);
alter table public.eventos drop constraint if exists eventos_reserva_cupo;
alter table public.eventos add constraint eventos_reserva_cupo check (not reserva or cupo is not null);

create table if not exists public.reservas (
  evento_id  uuid not null references public.eventos(id) on delete cascade,
  dia        date not null,
  arquero_id uuid not null references public.perfiles(id) on delete cascade,
  club_id    uuid not null references public.clubes(id) on delete cascade,
  creado_por uuid references public.perfiles(id) on delete set null,
  creado_el  timestamptz not null default clock_timestamp(),
  primary key (evento_id, dia, arquero_id)
);
create index if not exists reservas_dia_idx on public.reservas (evento_id, dia, creado_el);
create index if not exists reservas_arquero_idx on public.reservas (arquero_id);
create index if not exists reservas_club_idx on public.reservas (club_id, dia);
create index if not exists reservas_creado_por_idx on public.reservas (creado_por);

-- ¿Ya empezó esa clase? (hora de Argentina; sin hora = empieza a las 00:00 de ese día)
create or replace function public.clase_empezo(e public.eventos, p_dia date) returns boolean
language sql stable set search_path = '' as $$
  select (now() at time zone 'America/Argentina/Buenos_Aires') >= (p_dia + coalesce(e.hora_inicio, time '00:00'));
$$;

-- Lugar en la fila de ese día (1, 2, 3…): los primeros "cupo" tienen lugar.
create or replace function public.posicion_reserva(p_evento uuid, p_dia date, p_arquero uuid) returns int
language sql stable security definer set search_path = '' as $$
  select x.n from (
    select r.arquero_id, row_number() over (order by r.creado_el, r.arquero_id)::int n
    from public.reservas r where r.evento_id = p_evento and r.dia = p_dia
  ) x where x.arquero_id = p_arquero;
$$;
revoke execute on function public.posicion_reserva(uuid, date, uuid) from public, anon;
grant execute on function public.posicion_reserva(uuid, date, uuid) to authenticated;

-- Quién puede reservar (o cancelar) por un arquero.
create or replace function public.puede_reservar(p_evento uuid, p_dia date, p_arquero uuid, p_club uuid) returns boolean
language plpgsql stable security definer set search_path = '' as $$
declare e public.eventos;
begin
  select * into e from public.eventos where id = p_evento;
  if not found or e.club_id <> p_club or not e.reserva or not public.evento_ocurre(e, p_dia) then return false; end if;
  if not exists (select 1 from public.membresias m where m.usuario_id = p_arquero and m.club_id = p_club and m.estado = 'aprobado') then
    return false;
  end if;
  if public.es_admin_de(p_club) or public.es_entrenador_de(p_club) or public.es_superadmin() then return true; end if;
  -- El arquero (o su tutor/a), hasta que empieza la clase.
  return not public.clase_empezo(e, p_dia) and public.es_miembro_de(p_club)
    and (p_arquero = (select auth.uid()) or public.es_tutor_de(p_arquero));
end $$;
revoke execute on function public.puede_reservar(uuid, date, uuid, uuid) from public, anon;
grant execute on function public.puede_reservar(uuid, date, uuid, uuid) to authenticated;

alter table public.reservas enable row level security;
create policy reservas_ver on public.reservas for select to authenticated
  using (public.es_admin_de(club_id) or public.es_entrenador_de(club_id) or public.es_superadmin()
    or arquero_id = (select auth.uid()) or public.es_tutor_de(arquero_id));
create policy reservas_crear on public.reservas for insert to authenticated
  with check (creado_por = (select auth.uid()) and public.puede_reservar(evento_id, dia, arquero_id, club_id));
create policy reservas_cancelar on public.reservas for delete to authenticated
  using (public.puede_reservar(evento_id, dia, arquero_id, club_id));

-- Lo que ve cualquier socio: cuántos reservaron cada clase y, para mí y mis menores, en qué lugar de la fila estamos.
-- Filas con arquero_id null = total de ese día; con arquero_id = una reserva propia (o de un menor a cargo).
create or replace function public.estado_reservas(p_club uuid, p_desde date, p_hasta date)
returns table (evento_id uuid, dia date, total int, arquero_id uuid, posicion int)
language plpgsql stable security definer set search_path = '' as $$
begin
  if not (public.es_miembro_de(p_club) or public.es_superadmin()) then raise exception 'Solo socios del club.'; end if;
  return query
    with fila as (
      select r.evento_id, r.dia, r.arquero_id,
        row_number() over (partition by r.evento_id, r.dia order by r.creado_el, r.arquero_id)::int n,
        count(*) over (partition by r.evento_id, r.dia)::int tot
      from public.reservas r where r.club_id = p_club and r.dia between p_desde and p_hasta
    )
    select distinct f.evento_id, f.dia, f.tot, null::uuid, null::int from fila f
    union all
    select f.evento_id, f.dia, f.tot, f.arquero_id, f.n from fila f
    where f.arquero_id = (select auth.uid()) or public.es_tutor_de(f.arquero_id);
end $$;
revoke execute on function public.estado_reservas(uuid, date, date) from public, anon;
grant execute on function public.estado_reservas(uuid, date, date) to authenticated;

-- Al cancelar: si el que se fue tenía lugar, sube el primero de la espera y le avisamos.
create or replace function public.al_cancelar_reserva() returns trigger
language plpgsql security definer set search_path = '' as $$
declare e public.eventos; v_antes int; v_sube uuid; v_nombre text;
begin
  -- Si se borra por arrastre (se borró la clase o el socio), no avisamos.
  if pg_trigger_depth() > 1 then return null; end if;
  select * into e from public.eventos where id = old.evento_id;
  if not found or not e.reserva or e.cupo is null or public.clase_empezo(e, old.dia) then return null; end if;
  -- ¿Tenía lugar? (cuántos reservaron antes que él)
  select count(*) into v_antes from public.reservas r
  where r.evento_id = old.evento_id and r.dia = old.dia and (r.creado_el, r.arquero_id) < (old.creado_el, old.arquero_id);
  if v_antes >= e.cupo then return null; end if; -- estaba en espera: no sube nadie
  -- El que ahora quedó último con lugar (posición = cupo) es el que subió.
  select x.arquero_id into v_sube from (
    select r.arquero_id, row_number() over (order by r.creado_el, r.arquero_id) n
    from public.reservas r where r.evento_id = old.evento_id and r.dia = old.dia
  ) x where x.n = e.cupo;
  if v_sube is null then return null; end if;
  select coalesce(nullif(p.alias, ''), p.nombre) into v_nombre from public.perfiles p where p.id = v_sube;
  perform public.encolar_push('calendario', public.quien_recibe(v_sube),
    '¡Tenés lugar!',
    case when v_sube = any(public.quien_recibe(v_sube)) then 'Se liberó un lugar en ' else 'Se liberó un lugar para ' || coalesce(v_nombre, 'tu menor') || ' en ' end
      || e.titulo || ' del ' || to_char(old.dia, 'DD/MM') || coalesce(' a las ' || to_char(e.hora_inicio, 'HH24:MI'), '') || '.',
    '/calendario?dia=' || old.dia, 'reserva-sube:' || old.evento_id || ':' || old.dia || ':' || v_sube);
  return null;
end $$;
drop trigger if exists al_cancelar_reserva on public.reservas;
create trigger al_cancelar_reserva after delete on public.reservas for each row execute function public.al_cancelar_reserva();

-- Asistencia con reserva: el arquero (o su tutor/a) marca "Vine" solo si tenía lugar.
create or replace function public.puede_marcar_asistencia(p_evento uuid, p_dia date, p_arquero uuid, p_club uuid) returns boolean
language plpgsql stable security definer set search_path = '' as $$
declare e public.eventos; v_pos int;
begin
  select * into e from public.eventos where id = p_evento;
  if not found or e.club_id <> p_club or not e.asistencia or not public.evento_ocurre(e, p_dia) or p_dia > current_date then
    return false;
  end if;
  if not exists (select 1 from public.membresias m where m.usuario_id = p_arquero and m.club_id = p_club and m.estado = 'aprobado') then
    return false;
  end if;
  if public.es_admin_de(p_club) or public.es_entrenador_de(p_club) or public.es_superadmin() then
    return true;
  end if;
  if not (p_dia = current_date and public.es_miembro_de(p_club) and (p_arquero = (select auth.uid()) or public.es_tutor_de(p_arquero))) then
    return false;
  end if;
  if e.reserva then
    v_pos := public.posicion_reserva(p_evento, p_dia, p_arquero);
    return v_pos is not null and v_pos <= e.cupo;
  end if;
  return true;
end $$;
