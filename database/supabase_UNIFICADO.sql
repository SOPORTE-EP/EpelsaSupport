-- ═══════════════════════════════════════════════════════════════════════
--  PORTAL DE SOPORTE · GRUPO EPELSA — INSTALACIÓN UNIFICADA DE LA BASE DE DATOS
--  Generado el 2026-12-28 · portal v2.13.4
--
--  Contiene TODOS los scripts SQL en el orden correcto. Se puede ejecutar de una vez
--  en Supabase > SQL Editor y se puede repetir sin problema (todo es idempotente).
--  Probado en PostgreSQL 16 (dos pasadas seguidas sin errores).
--
--  Después de ejecutarlo: crea tu cuenta y concédete el rango principal por SQL (ver LEEME):
--  update public.profiles set role='owner', status='approved' where email='tu_correo@ejemplo.com';
-- ═══════════════════════════════════════════════════════════════════════


-- ╔═══════════════════════════════════════════════════════════════════╗
-- ║ PARTE 01/21 · supabase_setup.sql
-- ║ Base: perfiles, datos (epelsa_data), registro de actividad, solicitudes de RMA, almacenamiento
-- ╚═══════════════════════════════════════════════════════════════════╝
-- ══════════════════════════════════════════════════════════════════════
--  PORTAL DE SOPORTE · Configuración de seguridad en Supabase
--  Ejecutar UNA VEZ en: Supabase → SQL Editor → New query → Run
--
--  ⚠ ORDEN: sube primero los archivos nuevos del portal a tu dominio.
--  Al terminar este script, las webs antiguas (que usaban la clave
--  pública sin iniciar sesión) dejarán de poder leer/escribir datos.
--  Es lo que se busca: solo administradores aprobados acceden a RMAs,
--  Calendario y Hojas de claves.
-- ══════════════════════════════════════════════════════════════════════

-- 0) TABLA DE DATOS (si el proyecto es nuevo y aún no existe) ──────────
create table if not exists public.epelsa_data (
  key   text primary key,
  value jsonb,
  ts    timestamptz default now()
);

-- 1) PERFILES ─────────────────────────────────────────────────────────
create table if not exists public.profiles (
  id           uuid primary key references auth.users(id) on delete cascade,
  email        text,
  nombre       text,
  empresa      text,                       -- lo que escribió el usuario al registrarse
  distribuidor text,                       -- distribuidor asignado por el admin (define sus RMAs)
  role         text not null default 'user'    check (role   in ('admin','user')),
  status       text not null default 'pending' check (status in ('pending','approved','rejected')),
  created_at   timestamptz not null default now()
);

-- Al crear una cuenta se crea su perfil: SIEMPRE usuario normal y pendiente de aprobar
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles(id, email, nombre, empresa)
  values (new.id, new.email,
          left(coalesce(new.raw_user_meta_data->>'nombre',''), 120),
          left(coalesce(new.raw_user_meta_data->>'empresa',''), 160))
  on conflict (id) do nothing;
  return new;
end $$;
drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- Funciones de ayuda (no se pueden manipular desde el navegador)
create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from public.profiles
                where id = auth.uid() and role = 'admin' and status = 'approved');
$$;
create or replace function public.is_approved() returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from public.profiles
                where id = auth.uid() and status = 'approved');
$$;
-- Clave de comparación: sin acentos, mayúsculas ni signos ("Pesajes García" = "pesajes garcia")
create or replace function public.norm_key(t text) returns text
language sql immutable as $$
  select regexp_replace(
           translate(lower(coalesce(t,'')), 'áéíóúüñàèìòùâêîôûäëïöç', 'aeiouunaeiouaeiouaeioc'),
           '[^a-z0-9]', '', 'g');
$$;

alter table public.profiles enable row level security;
drop policy if exists profiles_select on public.profiles;
drop policy if exists profiles_admin_update on public.profiles;
create policy profiles_select on public.profiles for select to authenticated
  using (id = auth.uid() or public.is_admin());
-- Nadie puede cambiarse a sí mismo el rol/estado: solo un administrador
create policy profiles_admin_update on public.profiles for update to authenticated
  using (public.is_admin()) with check (public.is_admin());

-- 2) DATOS INTERNOS (RMAs, calendario, claves) · SOLO ADMINISTRADORES ──
alter table public.epelsa_data enable row level security;
do $$ declare p record; begin
  for p in select policyname from pg_policies where schemaname='public' and tablename='epelsa_data' loop
    execute format('drop policy %I on public.epelsa_data', p.policyname);
  end loop;
end $$;
create policy epelsa_data_admin on public.epelsa_data for all to authenticated
  using (public.is_admin()) with check (public.is_admin());
revoke all on public.epelsa_data from anon;
grant select, insert, update, delete on public.epelsa_data to authenticated;   -- (las políticas RLS limitan quién puede qué)

-- 3) "MIS RMAs" PARA DISTRIBUIDORES ───────────────────────────────────
--  El usuario NO lee la tabla: esta función devuelve solo SUS RMAs y solo los
--  campos permitidos (número, estado, modelo, fecha, nº serie y anotaciones).
create or replace function public.mis_rmas() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare d text; blob jsonb; arr jsonb;
begin
  if not public.is_approved() then raise exception 'Cuenta no aprobada'; end if;
  select distribuidor into d from public.profiles where id = auth.uid();
  if public.norm_key(d) = '' then return '[]'::jsonb; end if;
  select value into blob from public.epelsa_data where key = 'rma_all';
  if blob is null then return '[]'::jsonb; end if;
  begin
    arr := case jsonb_typeof(blob->'epelsa_rma_data')
             when 'string' then (blob->>'epelsa_rma_data')::jsonb
             else blob->'epelsa_rma_data' end;
  exception when others then return '[]'::jsonb;
  end;
  if arr is null or jsonb_typeof(arr) <> 'array' then return '[]'::jsonb; end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'id',            e->'id',
             'fecha_apertura',e->'fecha_apertura',
             'estado',        e->'estado',
             'modelo',        e->'modelo',
             'modelos',       e->'modelos',
             'cantidad',      e->'cantidad',
             'num_serie',     e->'num_serie',
             'anotaciones',   coalesce(e->'anotaciones','[]'::jsonb))
           order by e->>'fecha_apertura' desc, e->>'id' desc)
    from jsonb_array_elements(arr) e
    where public.norm_key(e->>'cliente') = public.norm_key(d)
  ), '[]'::jsonb);
end $$;
revoke all on function public.mis_rmas() from public, anon;
grant execute on function public.mis_rmas() to authenticated;

-- 4) INCIDENCIAS (usuarios aprobados crean y ven las suyas; admin ve todas) ──
create table if not exists public.incidencias (
  id           bigint generated always as identity primary key,
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now(),
  user_id      uuid not null default auth.uid() references auth.users(id) on delete cascade,
  user_email   text,
  distribuidor text,
  asunto       text not null check (char_length(asunto) between 3 and 200),
  categoria    text,
  prioridad    text not null default 'Normal' check (prioridad in ('Baja','Normal','Alta','Urgente')),
  modelo       text,
  num_serie    text,
  descripcion  text check (char_length(descripcion) <= 8000),
  estado       text not null default 'Abierta' check (estado in ('Abierta','En curso','Resuelta','Cerrada'))
);
create table if not exists public.incidencia_msgs (
  id            bigint generated always as identity primary key,
  incidencia_id bigint not null references public.incidencias(id) on delete cascade,
  created_at    timestamptz not null default now(),
  user_id       uuid not null default auth.uid() references auth.users(id) on delete cascade,
  autor         text,
  es_admin      boolean not null default false,
  texto         text not null check (char_length(texto) between 1 and 8000)
);

-- El servidor fija quién es el autor y el estado inicial (no se puede falsificar)
create or replace function public.incidencias_before_ins() returns trigger
language plpgsql security definer set search_path = public as $$
declare p record;
begin
  select email, distribuidor into p from public.profiles where id = auth.uid();
  new.user_id := auth.uid();
  new.user_email := p.email;
  new.distribuidor := p.distribuidor;
  new.estado := 'Abierta';
  return new;
end $$;
drop trigger if exists incidencias_bi on public.incidencias;
create trigger incidencias_bi before insert on public.incidencias
  for each row execute function public.incidencias_before_ins();

create or replace function public.incidencias_before_upd() returns trigger
language plpgsql as $$
begin new.updated_at := now(); return new; end $$;
drop trigger if exists incidencias_bu on public.incidencias;
create trigger incidencias_bu before update on public.incidencias
  for each row execute function public.incidencias_before_upd();

create or replace function public.incmsgs_before_ins() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  new.user_id := auth.uid();
  new.es_admin := public.is_admin();
  new.autor := (select coalesce(nullif(nombre,''), email) from public.profiles where id = auth.uid());
  update public.incidencias set updated_at = now() where id = new.incidencia_id;
  return new;
end $$;
drop trigger if exists incmsgs_bi on public.incidencia_msgs;
create trigger incmsgs_bi before insert on public.incidencia_msgs
  for each row execute function public.incmsgs_before_ins();

alter table public.incidencias enable row level security;
alter table public.incidencia_msgs enable row level security;
drop policy if exists inc_select on public.incidencias;
drop policy if exists inc_insert on public.incidencias;
drop policy if exists inc_update on public.incidencias;
drop policy if exists inc_delete on public.incidencias;
create policy inc_select on public.incidencias for select to authenticated
  using (public.is_admin() or (user_id = auth.uid() and public.is_approved()));
create policy inc_insert on public.incidencias for insert to authenticated
  with check (public.is_approved());
create policy inc_update on public.incidencias for update to authenticated
  using (public.is_admin()) with check (public.is_admin());
create policy inc_delete on public.incidencias for delete to authenticated
  using (public.is_admin());

drop policy if exists msg_select on public.incidencia_msgs;
drop policy if exists msg_insert on public.incidencia_msgs;
create policy msg_select on public.incidencia_msgs for select to authenticated
  using (public.is_admin() or exists(select 1 from public.incidencias i
         where i.id = incidencia_id and i.user_id = auth.uid() and public.is_approved()));
create policy msg_insert on public.incidencia_msgs for insert to authenticated
  with check (public.is_admin() or (public.is_approved() and exists(select 1 from public.incidencias i
         where i.id = incidencia_id and i.user_id = auth.uid())));

revoke all on public.profiles, public.incidencias, public.incidencia_msgs from anon;
grant select, update on public.profiles to authenticated;
grant select, insert, update, delete on public.incidencias to authenticated;
grant select, insert on public.incidencia_msgs to authenticated;

-- 6) SOLICITUDES DE RMA (el distribuidor solicita · el administrador aprueba) ──
create table if not exists public.rma_solicitudes (
  id             bigint generated always as identity primary key,
  created_at     timestamptz not null default now(),
  user_id        uuid not null default auth.uid() references auth.users(id) on delete cascade,
  user_email     text,
  distribuidor   text,
  num_serie      text  not null check (char_length(btrim(num_serie)) between 1 and 600),
  modelos        jsonb not null check (jsonb_typeof(modelos) = 'array' and jsonb_array_length(modelos) between 1 and 30),
  contacto       text  check (char_length(contacto) <= 200),
  fallo          text  not null check (char_length(btrim(fallo)) between 3 and 2000),
  descripcion    text  not null check (char_length(btrim(descripcion)) between 3 and 8000),
  archivos       jsonb not null default '[]'::jsonb check (jsonb_typeof(archivos) = 'array' and jsonb_array_length(archivos) <= 3),
  estado         text  not null default 'Pendiente' check (estado in ('Pendiente','Aprobada','Rechazada')),
  motivo_rechazo text,
  rma_id         text,
  resuelta_at    timestamptz
);

-- El servidor fija quién solicita, su distribuidor y el estado inicial (no se puede falsificar)
create or replace function public.solicitudes_before_ins() returns trigger
language plpgsql security definer set search_path = public as $$
declare p record;
begin
  select email, distribuidor into p from public.profiles where id = auth.uid();
  if public.norm_key(p.distribuidor) = '' then
    raise exception 'Tu cuenta aún no tiene un distribuidor asignado. Contacta con Soporte.';
  end if;
  new.user_id := auth.uid();
  new.user_email := p.email;
  new.distribuidor := p.distribuidor;
  new.estado := 'Pendiente';
  new.motivo_rechazo := null; new.rma_id := null; new.resuelta_at := null;
  return new;
end $$;
drop trigger if exists solicitudes_bi on public.rma_solicitudes;
create trigger solicitudes_bi before insert on public.rma_solicitudes
  for each row execute function public.solicitudes_before_ins();

create or replace function public.solicitudes_before_upd() returns trigger
language plpgsql as $$
begin
  if old.estado = 'Pendiente' and new.estado <> 'Pendiente' then new.resuelta_at := now(); end if;
  return new;
end $$;
drop trigger if exists solicitudes_bu on public.rma_solicitudes;
create trigger solicitudes_bu before update on public.rma_solicitudes
  for each row execute function public.solicitudes_before_upd();

alter table public.rma_solicitudes enable row level security;
drop policy if exists sol_select on public.rma_solicitudes;
drop policy if exists sol_insert on public.rma_solicitudes;
drop policy if exists sol_update on public.rma_solicitudes;
drop policy if exists sol_delete on public.rma_solicitudes;
create policy sol_select on public.rma_solicitudes for select to authenticated
  using (public.is_admin() or (user_id = auth.uid() and public.is_approved()));
create policy sol_insert on public.rma_solicitudes for insert to authenticated
  with check (public.is_approved());
create policy sol_update on public.rma_solicitudes for update to authenticated
  using (public.is_admin()) with check (public.is_admin());
create policy sol_delete on public.rma_solicitudes for delete to authenticated
  using (public.is_admin());
revoke all on public.rma_solicitudes from anon;
grant select, insert, update, delete on public.rma_solicitudes to authenticated;

-- Lista de modelos del catálogo (solo nombres) para el desplegable del formulario
create or replace function public.catalogo_modelos() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare blob jsonb; cat jsonb;
begin
  if not public.is_approved() then raise exception 'Cuenta no aprobada'; end if;
  select value into blob from public.epelsa_data where key = 'rma_all';
  if blob is null then return '[]'::jsonb; end if;
  begin
    cat := case jsonb_typeof(blob->'epelsa_rma_catalog')
             when 'string' then (blob->>'epelsa_rma_catalog')::jsonb
             else blob->'epelsa_rma_catalog' end;
  exception when others then return '[]'::jsonb;
  end;
  if cat is null or jsonb_typeof(cat->'modelos') <> 'array' then return '[]'::jsonb; end if;
  return cat->'modelos';
end $$;
revoke all on function public.catalogo_modelos() from public, anon;
grant execute on function public.catalogo_modelos() to authenticated;

-- 5) TU CUENTA DE ADMINISTRADOR ───────────────────────────────────────
--  a) Abre el portal y regístrate con tu correo (y confirma el email si te lo pide).
--  b) Cambia el correo de abajo por el tuyo y ejecuta SOLO estas líneas:
--
-- update public.profiles set role = 'admin', status = 'approved'
--  where email = 'TU_CORREO@EJEMPLO.COM';
--
--  A partir de ahí apruebas al resto desde el portal → Usuarios.
create or replace function public.eliminar_usuario(uid uuid) returns void
language plpgsql security definer set search_path = public, auth as $$
begin
  if not public.is_admin() then raise exception 'Solo un administrador puede eliminar usuarios'; end if;
  if uid = auth.uid() then raise exception 'No puedes eliminar tu propia cuenta'; end if;
  delete from auth.users where id = uid;   -- borra también su perfil, incidencias y solicitudes (cascade)
end $$;
revoke all on function public.eliminar_usuario(uuid) from public, anon;
grant execute on function public.eliminar_usuario(uuid) to authenticated;


-- ╔═══════════════════════════════════════════════════════════════════╗
-- ║ PARTE 02/21 · supabase_solicitudes.sql
-- ║ Solicitudes de RMA de distribuidores (repite parte de setup; inocuo)
-- ╚═══════════════════════════════════════════════════════════════════╝
-- ══════════════════════════════════════════════════════════════════════
--  ACTUALIZACIÓN · Solicitudes de RMA
--  Si ya ejecutaste supabase_setup.sql antes, ejecuta SOLO este archivo
--  (Supabase → SQL Editor → New query → pegar → Run). Es seguro repetirlo.
-- ══════════════════════════════════════════════════════════════════════

-- 6) SOLICITUDES DE RMA (el distribuidor solicita · el administrador aprueba) ──
create table if not exists public.rma_solicitudes (
  id             bigint generated always as identity primary key,
  created_at     timestamptz not null default now(),
  user_id        uuid not null default auth.uid() references auth.users(id) on delete cascade,
  user_email     text,
  distribuidor   text,
  num_serie      text  not null check (char_length(btrim(num_serie)) between 1 and 600),
  modelos        jsonb not null check (jsonb_typeof(modelos) = 'array' and jsonb_array_length(modelos) between 1 and 30),
  contacto       text  check (char_length(contacto) <= 200),
  fallo          text  not null check (char_length(btrim(fallo)) between 3 and 2000),
  descripcion    text  not null check (char_length(btrim(descripcion)) between 3 and 8000),
  archivos       jsonb not null default '[]'::jsonb check (jsonb_typeof(archivos) = 'array' and jsonb_array_length(archivos) <= 3),
  estado         text  not null default 'Pendiente' check (estado in ('Pendiente','Aprobada','Rechazada')),
  motivo_rechazo text,
  rma_id         text,
  resuelta_at    timestamptz
);

-- El servidor fija quién solicita, su distribuidor y el estado inicial (no se puede falsificar)
create or replace function public.solicitudes_before_ins() returns trigger
language plpgsql security definer set search_path = public as $$
declare p record;
begin
  select email, distribuidor into p from public.profiles where id = auth.uid();
  if public.norm_key(p.distribuidor) = '' then
    raise exception 'Tu cuenta aún no tiene un distribuidor asignado. Contacta con Soporte.';
  end if;
  new.user_id := auth.uid();
  new.user_email := p.email;
  new.distribuidor := p.distribuidor;
  new.estado := 'Pendiente';
  new.motivo_rechazo := null; new.rma_id := null; new.resuelta_at := null;
  return new;
end $$;
drop trigger if exists solicitudes_bi on public.rma_solicitudes;
create trigger solicitudes_bi before insert on public.rma_solicitudes
  for each row execute function public.solicitudes_before_ins();

create or replace function public.solicitudes_before_upd() returns trigger
language plpgsql as $$
begin
  if old.estado = 'Pendiente' and new.estado <> 'Pendiente' then new.resuelta_at := now(); end if;
  return new;
end $$;
drop trigger if exists solicitudes_bu on public.rma_solicitudes;
create trigger solicitudes_bu before update on public.rma_solicitudes
  for each row execute function public.solicitudes_before_upd();

alter table public.rma_solicitudes enable row level security;
drop policy if exists sol_select on public.rma_solicitudes;
drop policy if exists sol_insert on public.rma_solicitudes;
drop policy if exists sol_update on public.rma_solicitudes;
drop policy if exists sol_delete on public.rma_solicitudes;
create policy sol_select on public.rma_solicitudes for select to authenticated
  using (public.is_admin() or (user_id = auth.uid() and public.is_approved()));
create policy sol_insert on public.rma_solicitudes for insert to authenticated
  with check (public.is_approved());
create policy sol_update on public.rma_solicitudes for update to authenticated
  using (public.is_admin()) with check (public.is_admin());
create policy sol_delete on public.rma_solicitudes for delete to authenticated
  using (public.is_admin());
revoke all on public.rma_solicitudes from anon;
grant select, insert, update, delete on public.rma_solicitudes to authenticated;

-- Lista de modelos del catálogo (solo nombres) para el desplegable del formulario
create or replace function public.catalogo_modelos() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare blob jsonb; cat jsonb;
begin
  if not public.is_approved() then raise exception 'Cuenta no aprobada'; end if;
  select value into blob from public.epelsa_data where key = 'rma_all';
  if blob is null then return '[]'::jsonb; end if;
  begin
    cat := case jsonb_typeof(blob->'epelsa_rma_catalog')
             when 'string' then (blob->>'epelsa_rma_catalog')::jsonb
             else blob->'epelsa_rma_catalog' end;
  exception when others then return '[]'::jsonb;
  end;
  if cat is null or jsonb_typeof(cat->'modelos') <> 'array' then return '[]'::jsonb; end if;
  return cat->'modelos';
end $$;
revoke all on function public.catalogo_modelos() from public, anon;
grant execute on function public.catalogo_modelos() to authenticated;


-- ╔═══════════════════════════════════════════════════════════════════╗
-- ║ PARTE 03/21 · supabase_roles.sql
-- ║ Roles (owner/admin/tech/user), is_admin/is_owner/is_staff/is_approved, políticas
-- ╚═══════════════════════════════════════════════════════════════════╝
-- ════════════════════════════════════════════════════════════════════
--  PORTAL DE SOPORTE · NIVELES DE ACCESO + REGISTRO DE ACTIVIDAD
--  Ejecutar UNA vez en Supabase > SQL Editor (se puede repetir sin problema).
--  ORDEN RECOMENDADO: 1) sube los archivos nuevos a GitHub  2) ejecuta este script
--                     3) ejecuta el bloque "PASO FINAL" con TU correo.
--
--  Niveles:
--    owner  ★ Administrador principal  (solo UNO; solo se concede desde aquí, nunca desde la web)
--    admin    Administrador            (edita; sin PIN, con botón «Modo edición»)
--    tech     Técnico                  (ve todo como un administrador, pero NO edita ni elimina)
--    user     Usuario / distribuidor   (Incidencias, Mis RMAs, Solicitar RMA)
-- ════════════════════════════════════════════════════════════════════

-- 1) ROLES ───────────────────────────────────────────────────────────
do $$ declare c record; begin
  for c in select conname from pg_constraint
           where conrelid = 'public.profiles'::regclass and contype = 'c'
             and pg_get_constraintdef(oid) ilike '%role%' loop
    execute format('alter table public.profiles drop constraint %I', c.conname);
  end loop;
end $$;
alter table public.profiles
  add constraint profiles_role_check check (role in ('owner','admin','tech','user'));
-- Solo puede existir UN administrador principal
create unique index if not exists profiles_un_owner on public.profiles ((role)) where role = 'owner';

-- Funciones de ayuda
--   is_admin() = puede ESCRIBIR (owner + admin) · is_staff() = puede VER todo (owner + admin + tech)
create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from public.profiles
                where id = auth.uid() and role in ('owner','admin') and status = 'approved');
$$;
create or replace function public.is_owner() returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from public.profiles
                where id = auth.uid() and role = 'owner' and status = 'approved');
$$;
create or replace function public.is_staff() returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from public.profiles
                where id = auth.uid() and role in ('owner','admin','tech') and status = 'approved');
$$;

-- 2) LECTURA PARA EL TÉCNICO (la escritura sigue siendo solo de owner/admin) ──
grant select, insert, update, delete on public.epelsa_data to authenticated;   -- necesario en proyectos nuevos de Supabase
drop policy if exists epelsa_data_staff_read on public.epelsa_data;
create policy epelsa_data_staff_read on public.epelsa_data for select to authenticated
  using (public.is_staff());

drop policy if exists profiles_select on public.profiles;
create policy profiles_select on public.profiles for select to authenticated
  using (id = auth.uid() or public.is_staff());

drop policy if exists inc_select on public.incidencias;
create policy inc_select on public.incidencias for select to authenticated
  using (public.is_staff() or (user_id = auth.uid() and public.is_approved()));

drop policy if exists msg_select on public.incidencia_msgs;
create policy msg_select on public.incidencia_msgs for select to authenticated
  using (public.is_staff() or exists(select 1 from public.incidencias i
         where i.id = incidencia_id and i.user_id = auth.uid() and public.is_approved()));

drop policy if exists sol_select on public.rma_solicitudes;
create policy sol_select on public.rma_solicitudes for select to authenticated
  using (public.is_staff() or (user_id = auth.uid() and public.is_approved()));

-- 3) REGLAS SOBRE QUIÉN PUEDE CAMBIAR ROLES (el servidor las impone, no la web) ──
alter table public.profiles add column if not exists departamento text check (char_length(departamento) <= 60);
create or replace function public.profiles_guard() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then return new; end if;            -- SQL Editor / mantenimiento
  if old.role = 'owner' and (new.role <> old.role or new.status <> old.status) then
    raise exception 'El administrador principal no se puede modificar';
  end if;
  if new.role = 'owner' and old.role <> 'owner' then
    raise exception 'El rango de administrador principal solo se concede desde la base de datos';
  end if;
  if new.role <> old.role and (new.role = 'admin' or old.role = 'admin') and not public.is_owner() then
    raise exception 'Solo el administrador principal puede conceder o retirar el rol de administrador';
  end if;
  if old.role = 'admin' and not public.is_owner() and old.id <> auth.uid()
     and (new.status <> old.status or new.distribuidor is distinct from old.distribuidor
          or new.departamento is distinct from old.departamento) then
    raise exception 'Solo el administrador principal puede modificar a otros administradores';
  end if;
  if old.id = auth.uid() and (new.role <> old.role or new.status <> old.status) then
    raise exception 'No puedes cambiar tu propio rol o estado';
  end if;
  if new.role in ('tech','admin') and coalesce(btrim(new.departamento),'') = ''
     and (new.role is distinct from old.role or (new.status = 'approved' and old.status is distinct from 'approved')) then
    raise exception 'Elige el departamento del empleado antes de asignar el rol o aprobarlo';
  end if;
  return new;
end $$;
drop trigger if exists profiles_guard_bu on public.profiles;
create trigger profiles_guard_bu before update on public.profiles
  for each row execute function public.profiles_guard();

-- Eliminar usuarios: nunca al principal; a un administrador solo el principal
create or replace function public.eliminar_usuario(uid uuid) returns void
language plpgsql security definer set search_path = public, auth as $$
declare r text;
begin
  if not public.is_owner() then raise exception 'Solo el administrador principal puede eliminar usuarios'; end if;
  if uid = auth.uid() then raise exception 'No puedes eliminar tu propia cuenta'; end if;
  select role into r from public.profiles where id = uid;
  if r = 'owner' then raise exception 'El administrador principal no se puede eliminar'; end if;
  if r = 'admin' and not public.is_owner() then
    raise exception 'Solo el administrador principal puede eliminar a un administrador';
  end if;
  delete from auth.users where id = uid;   -- borra también su perfil, incidencias y solicitudes (cascade)
end $$;
revoke all on function public.eliminar_usuario(uuid) from public, anon;
grant execute on function public.eliminar_usuario(uuid) to authenticated;

-- 4) REGISTRO DE ACTIVIDAD (solo lo ve el administrador principal) ─────
create table if not exists public.actividad (
  id         bigint generated always as identity primary key,
  ts         timestamptz not null default now(),
  user_id    uuid,
  user_email text,
  user_role  text,
  app        text not null,
  accion     text not null,
  detalle    jsonb
);
create index if not exists actividad_ts on public.actividad (ts desc);
alter table public.actividad enable row level security;
drop policy if exists act_select on public.actividad;
create policy act_select on public.actividad for select to authenticated using (public.is_admin());
revoke all on public.actividad from anon, authenticated;
grant select on public.actividad to authenticated;     -- (RLS: solo el principal ve filas)

-- Escritura interna (nunca falla la operación original si el registro falla)
create or replace function public._audit(p_app text, p_accion text, p_det jsonb default null) returns void
language plpgsql security definer set search_path = public as $$
declare p record;
begin
  select email, role into p from public.profiles where id = auth.uid();
  insert into public.actividad(user_id, user_email, user_role, app, accion, detalle)
  values (auth.uid(), case when auth.uid() is null then 'sistema' else p.email end, p.role,
          left(p_app, 60), left(p_accion, 240), p_det);
exception when others then null;
end $$;
revoke all on function public._audit(text, text, jsonb) from public, anon, authenticated;

-- Eventos que envía la web (activar modo edición, exportaciones…)
create or replace function public.log_actividad(p_app text, p_accion text, p_detalle jsonb default null) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then return; end if;
  perform public._audit(p_app, p_accion,
          case when p_detalle is not null and length(p_detalle::text) <= 4000 then p_detalle end);
end $$;
revoke all on function public.log_actividad(text, text, jsonb) from public, anon;
grant execute on function public.log_actividad(text, text, jsonb) to authenticated;

-- El principal puede borrar entradas antiguas (mínimo 30 días)
create or replace function public.purgar_actividad(dias int) returns int
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  if not public.is_owner() then raise exception 'Solo el administrador principal'; end if;
  if dias < 30 then raise exception 'Mínimo 30 días'; end if;
  delete from public.actividad where ts < now() - make_interval(days => dias);
  get diagnostics n = row_count;
  perform public._audit('Registro', 'Registro purgado (más de ' || dias || ' días)', jsonb_build_object('filas', n));
  return n;
end $$;
revoke all on function public.purgar_actividad(int) from public, anon;
grant execute on function public.purgar_actividad(int) to authenticated;

-- 5) DETECCIÓN AUTOMÁTICA DE CAMBIOS EN LOS DATOS ────────────────────
create or replace function public._unwrap(v jsonb) returns jsonb
language plpgsql immutable as $$
begin
  if v is null then return null; end if;
  if jsonb_typeof(v) = 'string' then return (v #>> '{}')::jsonb; end if;
  return v;
exception when others then return null;
end $$;

-- Texto corto para identificar un registro (sin datos sensibles como contraseñas)
create or replace function public._lbl(e jsonb) returns text
language sql immutable as $$
  select left(coalesce(string_agg(x.v, ' · ' order by x.o), ''), 140) from (
    select o, e->>k as v
    from unnest(array['id','ID_Orden','cliente','Nombre','nombre','name','modelo','title','titulo','date','fecha','tipo','type','user','estado'])
         with ordinality as t(k, o)
    where jsonb_typeof(e->k) in ('string','number') and coalesce(e->>k,'') <> ''
    order by o limit 3
  ) x;
$$;

-- Compara dos listas de registros (por su campo identificador) y anota lo creado/modificado/eliminado
create or replace function public._audit_diff(p_app text, p_obj text, p_old jsonb, p_new jsonb, p_idk text) returns void
language plpgsql security definer set search_path = public as $$
declare r record; campos text[]; n int := 0; tot int := 0; lim int := 20; det jsonb;
begin
  if p_new is null or jsonb_typeof(p_new) <> 'array' then return; end if;
  if p_old is null or jsonb_typeof(p_old) <> 'array' then p_old := '[]'::jsonb; end if;
  for r in
    select coalesce(nw.id, od.id) as id, nw.e as ne, od.e as oe
    from (select e->>p_idk as id, e from jsonb_array_elements(p_new) e) nw
    full join (select e->>p_idk as id, e from jsonb_array_elements(p_old) e) od on nw.id = od.id
    where nw.e is distinct from od.e
  loop
    tot := tot + 1;
    if n >= lim then continue; end if;
    n := n + 1;
    if r.oe is null then
      perform public._audit(p_app, p_obj || ' creado', jsonb_build_object('id', r.id, 'resumen', public._lbl(r.ne)));
    elsif r.ne is null then
      perform public._audit(p_app, p_obj || ' eliminado', jsonb_build_object('id', r.id, 'resumen', public._lbl(r.oe)));
    else
      select array_agg(k order by k) into campos from (
        select key as k from jsonb_each(r.ne)
        union select key from jsonb_each(r.oe)) f
      where (r.ne -> k) is distinct from (r.oe -> k);
      det := jsonb_build_object('id', r.id, 'resumen', public._lbl(r.ne), 'campos', to_jsonb(coalesce(campos, '{}')));
      if (r.ne->>'estado') is distinct from (r.oe->>'estado') then
        det := det || jsonb_build_object('estado', jsonb_build_object('de', r.oe->>'estado', 'a', r.ne->>'estado'));
      end if;
      perform public._audit(p_app, p_obj || ' modificado', det);
    end if;
  end loop;
  if tot > n then
    perform public._audit(p_app, '… y ' || (tot - n) || ' cambios más en ' || lower(p_obj), null);
  end if;
end $$;
revoke all on function public._audit_diff(text, text, jsonb, jsonb, text) from public, anon, authenticated;

create or replace function public.epelsa_data_audit() returns trigger
language plpgsql security definer set search_path = public as $$
declare ov jsonb; nv jsonb; k text; t text;
begin
  begin
    ov := case when tg_op = 'UPDATE' then old.value else null end;
    nv := new.value;
    if ov is not distinct from nv then return new; end if;
    if new.key = 'rma_all' and jsonb_typeof(nv) = 'object' then
      perform public._audit_diff('RMAs', 'RMA', public._unwrap(ov -> 'epelsa_rma_data'), public._unwrap(nv -> 'epelsa_rma_data'), 'id');
      if (ov -> 'epelsa_rma_catalog') is distinct from (nv -> 'epelsa_rma_catalog') then
        perform public._audit('RMAs', 'Catálogo de distribuidores/modelos modificado', null);
      end if;
    elsif new.key = 'epelsa_cal_events' then
      perform public._audit_diff('Calendario', 'Solicitud/evento', public._unwrap(ov), public._unwrap(nv), 'id');
    elsif new.key = 'epelsa_cal_users' then
      perform public._audit_diff('Calendario', 'Empleado', public._unwrap(ov), public._unwrap(nv), 'id');
    elsif new.key = 'epelsa_cal_holidays' then
      perform public._audit_diff('Calendario', 'Festivo', public._unwrap(ov), public._unwrap(nv), 'id');
    elsif new.key = 'algo_all' and jsonb_typeof(nv) = 'object' then
      for t in select key from jsonb_each(nv) where jsonb_typeof(value) = 'array' loop
        perform public._audit_diff('Passwords', 'Registro ' || t, ov -> t, nv -> t, 'ID_Orden');
      end loop;
    elsif new.key like '%pin%' then
      null;
    else
      perform public._audit('Datos', 'Clave «' || new.key || '» modificada', null);
    end if;
  exception when others then null;
  end;
  return new;
end $$;
drop trigger if exists epelsa_data_audit_t on public.epelsa_data;
create trigger epelsa_data_audit_t after insert or update on public.epelsa_data
  for each row execute function public.epelsa_data_audit();

-- Usuarios: cambios de rol / estado / distribuidor y eliminaciones
create or replace function public.profiles_audit() returns trigger
language plpgsql security definer set search_path = public as $$
declare ch jsonb := '{}'::jsonb;
begin
  begin
    if tg_op = 'UPDATE' then
      if auth.uid() is null or auth.uid() = old.id and new.role = old.role and new.status = old.status then return new; end if;
      if new.role is distinct from old.role then ch := ch || jsonb_build_object('rol', jsonb_build_object('de', old.role, 'a', new.role)); end if;
      if new.status is distinct from old.status then ch := ch || jsonb_build_object('estado', jsonb_build_object('de', old.status, 'a', new.status)); end if;
      if new.distribuidor is distinct from old.distribuidor then ch := ch || jsonb_build_object('distribuidor', jsonb_build_object('de', old.distribuidor, 'a', new.distribuidor)); end if;
      if ch <> '{}'::jsonb then
        perform public._audit('Usuarios', 'Usuario modificado', jsonb_build_object('usuario', new.email, 'cambios', ch));
      end if;
    elsif tg_op = 'DELETE' then
      perform public._audit('Usuarios', 'Usuario eliminado', jsonb_build_object('usuario', old.email, 'rol', old.role));
    end if;
  exception when others then null;
  end;
  return coalesce(new, old);
end $$;
drop trigger if exists profiles_audit_t on public.profiles;
create trigger profiles_audit_t after update or delete on public.profiles
  for each row execute function public.profiles_audit();

-- Incidencias: cambios de estado y eliminaciones (hechos por el personal)
create or replace function public.incidencias_audit() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  begin
    if tg_op = 'UPDATE' and new.estado is distinct from old.estado then
      perform public._audit('Incidencias', 'Estado de incidencia cambiado',
        jsonb_build_object('id', new.id, 'asunto', new.asunto, 'estado', jsonb_build_object('de', old.estado, 'a', new.estado)));
    elsif tg_op = 'DELETE' then
      perform public._audit('Incidencias', 'Incidencia eliminada', jsonb_build_object('id', old.id, 'asunto', old.asunto, 'usuario', old.user_email));
    end if;
  exception when others then null;
  end;
  return coalesce(new, old);
end $$;
drop trigger if exists incidencias_audit_t on public.incidencias;
create trigger incidencias_audit_t after update or delete on public.incidencias
  for each row execute function public.incidencias_audit();

-- Solicitudes de RMA: aprobadas / rechazadas
create or replace function public.solicitudes_audit() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  begin
    if new.estado is distinct from old.estado then
      perform public._audit('Solicitudes RMA', 'Solicitud ' || lower(new.estado),
        jsonb_build_object('id', new.id, 'distribuidor', new.distribuidor, 'rma', new.rma_id, 'motivo_rechazo', new.motivo_rechazo));
    end if;
  exception when others then null;
  end;
  return new;
end $$;
drop trigger if exists solicitudes_audit_t on public.rma_solicitudes;
create trigger solicitudes_audit_t after update on public.rma_solicitudes
  for each row execute function public.solicitudes_audit();

-- 6) LIMPIEZA: los PIN ya no se usan (y no deben quedar legibles para el técnico) ──
delete from public.epelsa_data where key in ('epelsa_cal_pin', 'algo_pin');
update public.epelsa_data set value = value - 'epelsa_rma_pin' where key = 'rma_all' and value ? 'epelsa_rma_pin';

-- ════════════════════════════════════════════════════════════════════
--  PASO FINAL · ejecuta SOLO este bloque aparte, cambiando el correo por el TUYO.
--  Te convierte en ★ Administrador principal (solo puede haber uno).
-- ════════════════════════════════════════════════════════════════════
-- update public.profiles set role = 'owner', status = 'approved' where email = 'tu_correo@ejemplo.com';
--
--  Para crear un Técnico (o cualquier nivel) normalmente se hace desde la web (Usuarios).
--  Para traspasar el rango principal a otra persona en el futuro:
--    update public.profiles set role = 'admin' where role = 'owner';
--    update public.profiles set role = 'owner' where email = 'nuevo@ejemplo.com';


-- ╔═══════════════════════════════════════════════════════════════════╗
-- ║ PARTE 04/21 · supabase_usuarios.sql
-- ║ Gestión de usuarios
-- ╚═══════════════════════════════════════════════════════════════════╝
-- ════════════════════════════════════════════════════════════════════
--  USUARIOS: eliminar cuentas SOLO el administrador principal + datos de registro
--  Ejecutar en Supabase > SQL Editor (se puede repetir sin problema).
-- ════════════════════════════════════════════════════════════════════
alter table public.profiles add column if not exists telefono text check (char_length(telefono) <= 40);
alter table public.profiles add column if not exists politica_aceptada_at timestamptz;

-- Al registrarse se guardan también el teléfono y la fecha de aceptación de la política de privacidad
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles(id, email, nombre, empresa, telefono, politica_aceptada_at)
  values (new.id, new.email,
          left(coalesce(new.raw_user_meta_data->>'nombre',''), 120),
          left(coalesce(new.raw_user_meta_data->>'empresa',''), 160),
          left(coalesce(new.raw_user_meta_data->>'telefono',''), 40),
          case when coalesce(new.raw_user_meta_data->>'politica_aceptada_at','') ~ '^\d{4}-\d{2}-\d{2}T'
               then (new.raw_user_meta_data->>'politica_aceptada_at')::timestamptz end)
  on conflict (id) do nothing;
  return new;
exception when others then
  insert into public.profiles(id, email) values (new.id, new.email) on conflict (id) do nothing;
  return new;
end $$;

-- Eliminar usuarios: solo el administrador principal
create or replace function public.eliminar_usuario(uid uuid) returns void
language plpgsql security definer set search_path = public, auth as $$
begin
  if not public.is_owner() then raise exception 'Solo el administrador principal puede eliminar usuarios'; end if;
  if uid = auth.uid() then raise exception 'No puedes eliminar tu propia cuenta'; end if;
  delete from auth.users where id = uid;   -- borra también su perfil, incidencias y solicitudes (cascade)
end $$;
revoke all on function public.eliminar_usuario(uuid) from public, anon;
grant execute on function public.eliminar_usuario(uuid) to authenticated;


-- ╔═══════════════════════════════════════════════════════════════════╗
-- ║ PARTE 05/21 · supabase_empleado.sql
-- ║ Rol Empleado
-- ╚═══════════════════════════════════════════════════════════════════╝
-- ════════════════════════════════════════════════════════════════════
--  EMPLEADO: puede abrir RMAs y generar hojas de claves (v2.5)
--  Ejecutar en Supabase > SQL Editor (se puede repetir sin problema).
--  RMAs y hojas de claves viven en dos registros de epelsa_data ('rma_all' y 'algo_all');
--  la web solo deja al Empleado abrir RMAs / generar hojas, pero técnicamente el registro
--  entero es escribible por el personal.
-- ════════════════════════════════════════════════════════════════════
drop policy if exists epelsa_data_emp_ins on public.epelsa_data;
drop policy if exists epelsa_data_emp_upd on public.epelsa_data;
create policy epelsa_data_emp_ins on public.epelsa_data for insert to authenticated
  with check (public.is_staff() and key in ('rma_all','algo_all'));
create policy epelsa_data_emp_upd on public.epelsa_data for update to authenticated
  using (public.is_staff() and key in ('rma_all','algo_all'))
  with check (public.is_staff() and key in ('rma_all','algo_all'));


-- ╔═══════════════════════════════════════════════════════════════════╗
-- ║ PARTE 06/21 · supabase_departamentos.sql
-- ║ Departamentos
-- ╚═══════════════════════════════════════════════════════════════════╝
-- ════════════════════════════════════════════════════════════════════
--  DEPARTAMENTOS de los empleados (técnicos/administradores) · v2.1
--  Ejecutar en Supabase > SQL Editor (se puede repetir sin problema).
-- ════════════════════════════════════════════════════════════════════
alter table public.profiles add column if not exists departamento text check (char_length(departamento) <= 60);

create or replace function public.profiles_guard() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then return new; end if;            -- SQL Editor / mantenimiento
  if old.role = 'owner' and (new.role <> old.role or new.status <> old.status) then
    raise exception 'El administrador principal no se puede modificar';
  end if;
  if new.role = 'owner' and old.role <> 'owner' then
    raise exception 'El rango de administrador principal solo se concede desde la base de datos';
  end if;
  if new.role <> old.role and (new.role = 'admin' or old.role = 'admin') and not public.is_owner() then
    raise exception 'Solo el administrador principal puede conceder o retirar el rol de administrador';
  end if;
  if old.role = 'admin' and not public.is_owner() and old.id <> auth.uid()
     and (new.status <> old.status or new.distribuidor is distinct from old.distribuidor
          or new.departamento is distinct from old.departamento) then
    raise exception 'Solo el administrador principal puede modificar a otros administradores';
  end if;
  if old.id = auth.uid() and (new.role <> old.role or new.status <> old.status) then
    raise exception 'No puedes cambiar tu propio rol o estado';
  end if;
  -- Un empleado o administrador necesita departamento al darle el rol o al aprobarlo
  if new.role in ('tech','admin') and coalesce(btrim(new.departamento),'') = ''
     and (new.role is distinct from old.role or (new.status = 'approved' and old.status is distinct from 'approved')) then
    raise exception 'Elige el departamento del empleado antes de asignar el rol o aprobarlo';
  end if;
  return new;
end $$;
drop trigger if exists profiles_guard_bu on public.profiles;
create trigger profiles_guard_bu before update on public.profiles
  for each row execute function public.profiles_guard();

-- Cada empleado/administrador/principal puede fijar SU propio departamento
create or replace function public.set_mi_departamento(p text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_staff() then raise exception 'Solo el personal puede elegir departamento'; end if;
  if coalesce(btrim(p),'') = '' or char_length(p) > 60 then raise exception 'Departamento no válido'; end if;
  update public.profiles set departamento = btrim(p) where id = auth.uid();
end $$;
revoke all on function public.set_mi_departamento(text) from public, anon;
grant execute on function public.set_mi_departamento(text) to authenticated;


-- ╔═══════════════════════════════════════════════════════════════════╗
-- ║ PARTE 07/21 · supabase_actividad_admin.sql
-- ║ Actividad de administradores
-- ╚═══════════════════════════════════════════════════════════════════╝
-- ════════════════════════════════════════════════════════════════════
--  REGISTRO DE ACTIVIDAD: los administradores pueden verlo y exportarlo (2.4.0)
--  Borrar entradas sigue siendo solo del administrador principal (purgar_actividad).
--  Ejecutar en Supabase > SQL Editor (se puede repetir sin problema).
-- ════════════════════════════════════════════════════════════════════
drop policy if exists act_select on public.actividad;
create policy act_select on public.actividad for select to authenticated using (public.is_admin());


-- ╔═══════════════════════════════════════════════════════════════════╗
-- ║ PARTE 08/21 · supabase_eliminar_usuarios.sql
-- ║ Eliminar usuarios
-- ╚═══════════════════════════════════════════════════════════════════╝
-- Permite a un ADMIN eliminar usuarios (cuenta de acceso + perfil).
-- Ejecutar una vez en Supabase > SQL Editor. Se puede repetir sin problema.
create or replace function public.eliminar_usuario(uid uuid) returns void
language plpgsql security definer set search_path = public, auth as $$
begin
  if not public.is_owner() then raise exception 'Solo el administrador principal puede eliminar usuarios'; end if;
  if uid = auth.uid() then raise exception 'No puedes eliminar tu propia cuenta'; end if;
  delete from auth.users where id = uid;   -- borra también su perfil, incidencias y solicitudes (cascade)
end $$;
revoke all on function public.eliminar_usuario(uuid) from public, anon;
grant execute on function public.eliminar_usuario(uuid) to authenticated;


-- ╔═══════════════════════════════════════════════════════════════════╗
-- ║ PARTE 09/21 · supabase_incidencias.sql
-- ║ Incidencias v1
-- ╚═══════════════════════════════════════════════════════════════════╝
-- ════════════════════════════════════════════════════════════════════
--  PORTAL DE SOPORTE · INCIDENCIAS v2: ARCHIVOS ADJUNTOS, RMA RELACIONADO Y NOTAS INTERNAS
--  Ejecutar UNA vez en Supabase > SQL Editor (se puede repetir sin problema).
--  Requiere haber ejecutado antes supabase_roles.sql.
-- ════════════════════════════════════════════════════════════════════

-- 1) COLUMNAS NUEVAS ─────────────────────────────────────────────────
alter table public.incidencias     add column if not exists rma_id  text check (char_length(rma_id) <= 40);
alter table public.incidencia_msgs add column if not exists interna boolean not null default false;

-- 2) ARCHIVOS ADJUNTOS (metadatos en tabla · el archivo en Storage, bucket privado «incidencias») ──
create table if not exists public.incidencia_adjuntos (
  id            bigint generated always as identity primary key,
  incidencia_id bigint not null references public.incidencias(id) on delete cascade,
  msg_id        bigint references public.incidencia_msgs(id) on delete cascade,
  user_id       uuid   not null default auth.uid() references auth.users(id) on delete cascade,
  nombre        text   not null check (char_length(nombre) between 1 and 200),
  mime          text   check (char_length(mime) <= 150),
  size          bigint not null check (size between 1 and 5242880),
  path          text   not null unique check (char_length(path) <= 400),
  created_at    timestamptz not null default now()
);

create or replace function public.adjuntos_before_ins() returns trigger
language plpgsql security definer set search_path = public as $$
declare m record;
begin
  new.user_id := auth.uid();
  if (select count(*) from public.incidencia_adjuntos where incidencia_id = new.incidencia_id) >= 60 then
    raise exception 'Esta incidencia ya tiene el máximo de archivos adjuntos';
  end if;
  if split_part(new.path, '/', 1) <> new.incidencia_id::text then
    raise exception 'Ruta de archivo no válida';
  end if;
  if new.msg_id is not null then
    select incidencia_id, interna into m from public.incidencia_msgs where id = new.msg_id;
    if m.incidencia_id is distinct from new.incidencia_id then raise exception 'Mensaje no válido'; end if;
  end if;
  return new;
end $$;
drop trigger if exists adjuntos_bi on public.incidencia_adjuntos;
create trigger adjuntos_bi before insert on public.incidencia_adjuntos
  for each row execute function public.adjuntos_before_ins();

alter table public.incidencia_adjuntos enable row level security;
drop policy if exists adj_select on public.incidencia_adjuntos;
drop policy if exists adj_insert on public.incidencia_adjuntos;
drop policy if exists adj_delete on public.incidencia_adjuntos;
-- Los adjuntos de una nota interna solo los ve el personal
-- (función SECURITY DEFINER: la RLS de incidencia_msgs ocultaría la nota y falsearía la comprobación)
create or replace function public._msg_interna(p_id bigint) returns boolean
language sql stable security definer set search_path = public as
$$ select coalesce((select interna from public.incidencia_msgs where id = p_id), false) $$;
grant execute on function public._msg_interna(bigint) to authenticated;
create policy adj_select on public.incidencia_adjuntos for select to authenticated
  using (public.is_staff() or (
         exists(select 1 from public.incidencias i where i.id = incidencia_id and i.user_id = auth.uid() and public.is_approved())
         and (msg_id is null or not public._msg_interna(msg_id))));
create policy adj_insert on public.incidencia_adjuntos for insert to authenticated
  with check (public.is_admin() or (
         exists(select 1 from public.incidencias i where i.id = incidencia_id and i.user_id = auth.uid() and public.is_approved())));
create policy adj_delete on public.incidencia_adjuntos for delete to authenticated using (public.is_admin());
revoke all on public.incidencia_adjuntos from anon;
grant select, insert, delete on public.incidencia_adjuntos to authenticated;

-- 3) ALMACÉN DE ARCHIVOS (Storage) ──────────────────────────────────
insert into storage.buckets (id, name, public, file_size_limit)
values ('incidencias', 'incidencias', false, 5242880)
on conflict (id) do update set public = false, file_size_limit = 5242880;

-- ¿Puede el usuario leer / escribir en la carpeta de esta incidencia? (la carpeta se llama como el id)
create or replace function public.inc_file_ok(p_name text, p_write boolean) returns boolean
language plpgsql stable security definer set search_path = public as $$
declare iid bigint;
begin
  if split_part(p_name, '/', 1) !~ '^[0-9]{1,15}$' then return false; end if;
  iid := split_part(p_name, '/', 1)::bigint;
  if p_write then
    return public.is_admin() or exists(select 1 from public.incidencias i where i.id = iid and i.user_id = auth.uid() and public.is_approved());
  end if;
  return public.is_staff() or exists(select 1 from public.incidencias i where i.id = iid and i.user_id = auth.uid() and public.is_approved());
end $$;
revoke all on function public.inc_file_ok(text, boolean) from public, anon;
grant execute on function public.inc_file_ok(text, boolean) to authenticated;

drop policy if exists inc_files_select on storage.objects;
drop policy if exists inc_files_insert on storage.objects;
drop policy if exists inc_files_delete on storage.objects;
create policy inc_files_select on storage.objects for select to authenticated
  using (bucket_id = 'incidencias' and public.inc_file_ok(name, false));
create policy inc_files_insert on storage.objects for insert to authenticated
  with check (bucket_id = 'incidencias' and public.inc_file_ok(name, true));
create policy inc_files_delete on storage.objects for delete to authenticated
  using (bucket_id = 'incidencias' and public.is_admin());

-- 4) RMA RELACIONADO: el servidor comprueba que el RMA es del distribuidor ──
create or replace function public._rma_es_de(p_rma text, p_dist text) returns boolean
language plpgsql stable security definer set search_path = public as $$
declare arr jsonb;
begin
  arr := public._unwrap((select value from public.epelsa_data where key = 'rma_all') -> 'epelsa_rma_data');
  return exists(select 1 from jsonb_array_elements(arr) e
                where e->>'id' = p_rma and public.norm_key(e->>'cliente') = public.norm_key(p_dist)
                  and public.norm_key(p_dist) <> '');
exception when others then return false;
end $$;
revoke all on function public._rma_es_de(text, text) from public, anon, authenticated;

create or replace function public.incidencias_before_ins() returns trigger
language plpgsql security definer set search_path = public as $$
declare p record;
begin
  select email, distribuidor into p from public.profiles where id = auth.uid();
  new.user_id := auth.uid();
  new.user_email := p.email;
  new.distribuidor := p.distribuidor;
  new.estado := 'Abierta';
  if coalesce(new.rma_id, '') <> '' and not public.is_admin() and not public._rma_es_de(new.rma_id, p.distribuidor) then
    new.rma_id := null;      -- solo puede vincular RMAs propios
  end if;
  return new;
end $$;

-- 5) NOTAS INTERNAS: mensajes que el distribuidor no ve ───────────────
create or replace function public.incmsgs_before_ins() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  new.user_id := auth.uid();
  new.es_admin := public.is_admin();
  new.interna := coalesce(new.interna, false) and public.is_admin();
  new.autor := (select coalesce(nullif(nombre,''), email) from public.profiles where id = auth.uid());
  update public.incidencias set updated_at = now() where id = new.incidencia_id;
  return new;
end $$;

drop policy if exists msg_select on public.incidencia_msgs;
create policy msg_select on public.incidencia_msgs for select to authenticated
  using (public.is_staff() or (not interna and exists(select 1 from public.incidencias i
         where i.id = incidencia_id and i.user_id = auth.uid() and public.is_approved())));

-- Los avisos por email nunca se envían para notas internas (solo si ya instalaste supabase_avisos.sql)
do $outer$
begin
  if to_regprocedure('public.av_inc_msg()') is not null then
    execute $fn$
create or replace function public.av_inc_msg() returns trigger
language plpgsql security definer set search_path = public as $b$
declare i record;
begin
  begin
    if coalesce(to_jsonb(new)->>'interna', 'false') = 'true' then return new; end if;
    select id, asunto, user_email into i from public.incidencias where id = new.incidencia_id;
    if new.es_admin then
      if public._ev('inc_respuesta_soporte') then
        perform public._send_mail(array[i.user_email], 'Respuesta a tu incidencia #' || i.id,
          public._mail_html('Soporte ha respondido a tu incidencia #' || i.id,
            '<p style="color:#475569"><b>' || public._h(i.asunto) || '</b></p><p style="background:#f1f5f9;padding:10px 12px;border-radius:8px;white-space:pre-wrap">' ||
            public._h(left(new.texto, 800)) || '</p>', 'Abrir la conversación'));
      end if;
    elsif public._ev('inc_respuesta_usuario') then
      perform public._send_mail(public._staff_mails(), 'Nueva respuesta en la incidencia #' || i.id,
        public._mail_html('Respuesta en la incidencia #' || i.id,
          '<p style="color:#475569"><b>' || public._h(i.asunto) || '</b><br>' || public._h(coalesce(new.autor, '')) || ' ha escrito:</p>' ||
          '<p style="background:#f1f5f9;padding:10px 12px;border-radius:8px;white-space:pre-wrap">' || public._h(left(new.texto, 800)) || '</p>', 'Ver la incidencia'));
    end if;
  exception when others then null; end;
  return new;
end $b$;
$fn$;
  end if;
end $outer$;

-- 6) «VISTO»: respuestas de Soporte leídas por el distribuidor ──────────
--  Cuando el distribuidor abre una incidencia queda anotada la hora; las respuestas de Soporte
--  posteriores a esa hora cuentan como «nuevas». Funciona en cualquier dispositivo.
create table if not exists public.incidencia_vistas (
  incidencia_id bigint not null references public.incidencias(id) on delete cascade,
  user_id       uuid   not null,
  visto_at      timestamptz not null default now(),
  primary key (incidencia_id, user_id)
);
alter table public.incidencia_vistas enable row level security;
drop policy if exists vistas_select on public.incidencia_vistas;
create policy vistas_select on public.incidencia_vistas for select to authenticated using (user_id = auth.uid());
revoke all on public.incidencia_vistas from anon;
grant select on public.incidencia_vistas to authenticated;      -- se escribe solo con marcar_vista()

create or replace function public.marcar_vista(p_id bigint) returns void
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or not exists (select 1 from public.incidencias where id = p_id and user_id = auth.uid()) then return; end if;
  insert into public.incidencia_vistas(incidencia_id, user_id, visto_at) values (p_id, auth.uid(), now())
  on conflict (incidencia_id, user_id) do update set visto_at = now();
end $$;
revoke all on function public.marcar_vista(bigint) from public, anon;
grant execute on function public.marcar_vista(bigint) to authenticated;

create or replace function public.respuestas_nuevas() returns integer
language sql stable security definer set search_path = public as $$
  select count(*)::int
  from public.incidencia_msgs m
  join public.incidencias i on i.id = m.incidencia_id and i.user_id = auth.uid()
  left join public.incidencia_vistas v on v.incidencia_id = i.id and v.user_id = auth.uid()
  where m.es_admin and not coalesce(m.interna, false) and m.created_at > coalesce(v.visto_at, '-infinity'::timestamptz);
$$;
revoke all on function public.respuestas_nuevas() from public, anon;
grant execute on function public.respuestas_nuevas() to authenticated;


-- ╔═══════════════════════════════════════════════════════════════════╗
-- ║ PARTE 10/21 · supabase_incidencias2.sql
-- ║ Incidencias v2 (estados Pendiente / Por confirmar / Resuelto)
-- ╚═══════════════════════════════════════════════════════════════════╝
-- ════════════════════════════════════════════════════════════════════
--  INCIDENCIAS v3 · flujo de estados, turnos de respuesta, reaperturas
--  Ejecutar en Supabase → SQL Editor DESPUÉS de supabase_incidencias.sql (repetible).
--  · Estados: Pendiente (esperando a Soporte) · Por confirmar · Resuelto (final)
--  · El distribuidor solo puede escribir cuando Soporte ha respondido (y la incidencia no está cerrada)
--  · Responden y cambian estado/prioridad: técnicos, administradores y principal. Eliminar: solo el principal
--  · Categoría y nº de serie obligatorios; el distribuidor no fija la prioridad
--  · Reabrir una incidencia cerrada/resuelta crea una NUEVA incidencia enlazada
-- ════════════════════════════════════════════════════════════════════

-- 1) ESTADOS Y CATEGORÍAS ───────────────────────────────────────────
alter table public.incidencias drop constraint if exists incidencias_estado_check;
update public.incidencias set estado = case estado
  when 'Abierta' then 'Pendiente' when 'Escalada a I+D' then 'Pendiente'
  when 'En curso' then 'Por confirmar' when 'Pendiente de confirmar' then 'Por confirmar'
  when 'Resuelta' then 'Resuelto' when 'Cerrada' then 'Resuelto' else estado end;
alter table public.incidencias add constraint incidencias_estado_check
  check (estado in ('Pendiente','Por confirmar','Resuelto'));
alter table public.incidencias alter column estado set default 'Pendiente';
-- la prioridad pasa a calcularse sola por antigüedad (SLA) en la pantalla; se admite 'Crítica'
alter table public.incidencias drop constraint if exists incidencias_prioridad_check;
update public.incidencias set prioridad = 'Normal' where prioridad = 'Urgente';

update public.incidencias set categoria = case categoria
  when 'Avería de equipo' then 'Hardware' when 'Software / actualización' then 'Software'
  when 'Consulta técnica' then 'Consulta' when 'Etiquetas y plantillas' then 'Etiquetas' when 'Otro' then 'Otros'
  else categoria end
where categoria in ('Avería de equipo','Software / actualización','Consulta técnica','Etiquetas y plantillas','Otro');
alter table public.incidencias drop constraint if exists incidencias_categoria_check;
alter table public.incidencias add constraint incidencias_categoria_check
  check (categoria is null or categoria in ('Consulta','Hardware','Software','Etiquetas','Otros')) not valid;

alter table public.incidencias add column if not exists reabierta_de bigint references public.incidencias(id) on delete set null;

-- 2) PERMISOS: el personal (también técnicos) responde; solo el principal elimina ──
drop policy if exists inc_update on public.incidencias;
create policy inc_update on public.incidencias for update to authenticated
  using (public.is_staff()) with check (public.is_staff());
drop policy if exists inc_delete on public.incidencias;
create policy inc_delete on public.incidencias for delete to authenticated using (public.is_owner());

drop policy if exists msg_insert on public.incidencia_msgs;
create policy msg_insert on public.incidencia_msgs for insert to authenticated
  with check (public.is_staff() or (public.is_approved() and exists(select 1 from public.incidencias i
         where i.id = incidencia_id and i.user_id = auth.uid())));

drop policy if exists adj_insert on public.incidencia_adjuntos;
create policy adj_insert on public.incidencia_adjuntos for insert to authenticated
  with check (public.is_staff() or (exists(select 1 from public.incidencias i where i.id = incidencia_id and i.user_id = auth.uid() and public.is_approved())));

create or replace function public.inc_file_ok(p_name text, p_write boolean) returns boolean
language plpgsql stable security definer set search_path = public as $$
declare iid bigint;
begin
  if split_part(p_name, '/', 1) !~ '^[0-9]{1,15}$' then return false; end if;
  iid := split_part(p_name, '/', 1)::bigint;
  if p_write then
    return public.is_staff() or exists(select 1 from public.incidencias i where i.id = iid and i.user_id = auth.uid() and public.is_approved());
  end if;
  return public.is_staff() or exists(select 1 from public.incidencias i where i.id = iid and i.user_id = auth.uid() and public.is_approved());
end $$;

-- 3) ALTA DE INCIDENCIA: validaciones y prioridad solo para el personal ──────
create or replace function public.incidencias_before_ins() returns trigger
language plpgsql security definer set search_path = public as $$
declare p record;
begin
  if coalesce(current_setting('portal.reabrir', true), '') = '1' then   -- viene de reabrir_incidencia()
    new.estado := 'Pendiente'; return new;
  end if;
  select email, distribuidor into p from public.profiles where id = auth.uid();
  new.user_id := auth.uid();
  new.user_email := p.email;
  new.distribuidor := p.distribuidor;
  new.estado := 'Pendiente';
  new.reabierta_de := null;
  if not public.is_staff() then new.prioridad := 'Normal'; end if;
  if coalesce(new.rma_id, '') <> '' and not public.is_staff() and not public._rma_es_de(new.rma_id, p.distribuidor) then
    new.rma_id := null;
  end if;
  if btrim(coalesce(new.num_serie, '')) = '' then raise exception 'El nº de serie es obligatorio'; end if;
  if coalesce(new.categoria, '') not in ('Consulta','Hardware','Software','Etiquetas','Otros') then raise exception 'Elige una categoría'; end if;
  return new;
end $$;

-- El técnico solo puede cambiar estado, prioridad y RMA enlazado (el resto se conserva)
create or replace function public.incidencias_before_upd() returns trigger
language plpgsql as $$
begin
  if public.is_staff() and not public.is_admin() then
    new.asunto := old.asunto; new.categoria := old.categoria; new.modelo := old.modelo; new.num_serie := old.num_serie;
    new.descripcion := old.descripcion; new.user_id := old.user_id; new.user_email := old.user_email;
    new.distribuidor := old.distribuidor; new.created_at := old.created_at; new.reabierta_de := old.reabierta_de;
  end if;
  new.updated_at := now();
  return new;
end $$;

-- 4) TURNOS DE RESPUESTA ────────────────────────────────────────────
create or replace function public.incmsgs_before_ins() returns trigger
language plpgsql security definer set search_path = public as $$
declare st text; ult boolean;
begin
  new.user_id := auth.uid();
  new.es_admin := public.is_staff();
  new.interna := coalesce(new.interna, false) and public.is_staff();
  new.autor := (select coalesce(nullif(nombre,''), email) from public.profiles where id = auth.uid());
  select estado into st from public.incidencias where id = new.incidencia_id;
  if not public.is_staff() then
    if st in ('Resuelto') then raise exception 'La incidencia está cerrada: reábrela para continuar'; end if;
    select m.es_admin into ult from public.incidencia_msgs m
      where m.incidencia_id = new.incidencia_id and not coalesce(m.interna, false)
      order by m.created_at desc, m.id desc limit 1;
    if ult is distinct from true then raise exception 'Debes esperar la respuesta de Soporte antes de escribir de nuevo'; end if;
    update public.incidencias set updated_at = now(), estado = 'Pendiente' where id = new.incidencia_id;   -- vuelve a pendiente de respuesta
  else
    update public.incidencias set updated_at = now() where id = new.incidencia_id;
  end if;
  return new;
end $$;

-- No avisar al distribuidor de cambios de estado que provoca él mismo
do $outer$
begin
  if to_regprocedure('public.av_inc_estado()') is not null then
    execute $fn$
create or replace function public.av_inc_estado() returns trigger
language plpgsql security definer set search_path = public as $b$
begin
  begin
    if new.estado is distinct from old.estado and auth.uid() is distinct from new.user_id and public._ev('inc_estado') then
      perform public._send_mail(array[new.user_email], 'Tu incidencia #' || new.id || ' ahora está: ' || new.estado,
        public._mail_html('Tu incidencia #' || new.id || ' → ' || new.estado,
          '<p><b>' || public._h(new.asunto) || '</b></p><p>Estado: ' || public._h(old.estado) || ' → <b>' || public._h(new.estado) || '</b></p>', 'Ver la incidencia'));
    end if;
  exception when others then null; end;
  return new;
end $b$;
$fn$;
  end if;
end $outer$;

-- 5) REABRIR: crea una incidencia NUEVA con el mismo modelo, nº de serie y datos ──
create or replace function public.reabrir_incidencia(p_id bigint, p_motivo text default null) returns bigint
language plpgsql security definer set search_path = public as $$
declare o record; nid bigint; ex bigint;
begin
  select * into o from public.incidencias where id = p_id;
  if not found then raise exception 'Incidencia no encontrada'; end if;
  if not (public.is_staff() or (o.user_id = auth.uid() and public.is_approved())) then raise exception 'Sin permiso'; end if;
  if o.estado not in ('Resuelto') then raise exception 'Solo se pueden reabrir incidencias resueltas'; end if;
  select id into ex from public.incidencias where reabierta_de = p_id and estado not in ('Resuelto') limit 1;
  if ex is not null then raise exception 'Ya existe una reapertura en curso: la incidencia #%', ex; end if;
  perform set_config('portal.reabrir', '1', true);
  insert into public.incidencias(user_id, user_email, distribuidor, asunto, categoria, prioridad, modelo, num_serie, descripcion, rma_id, reabierta_de)
  values (o.user_id, o.user_email, o.distribuidor, left('Reapertura de #' || o.id || ' · ' || o.asunto, 200), o.categoria, o.prioridad,
          o.modelo, o.num_serie,
          left(coalesce(nullif(btrim(p_motivo), ''), '(sin motivo indicado)') || E'\n\n— Reabierta desde la incidencia #' || o.id, 8000),
          o.rma_id, o.id)
  returning id into nid;
  perform set_config('portal.reabrir', '', true);
  return nid;
end $$;
revoke all on function public.reabrir_incidencia(bigint, text) from public, anon;
grant execute on function public.reabrir_incidencia(bigint, text) to authenticated;


-- ╔═══════════════════════════════════════════════════════════════════╗
-- ║ PARTE 11/21 · supabase_incidencias3.sql
-- ║ Incidencias v3 (asignación, historial, prioridad)
-- ╚═══════════════════════════════════════════════════════════════════╝
-- ════════════════════════════════════════════════════════════════════
--  INCIDENCIAS v4 · asignación a personal, historial y registro con estadísticas
--  Ejecutar en Supabase → SQL Editor DESPUÉS de supabase_incidencias2.sql (repetible).
--  · Cada incidencia puede asignarse a un administrador o empleado (se la «toma» o la asigna un admin)
--  · Se guarda quién la abrió el trabajo (asignó) y quién la resolvió (cerró), con fecha
--  · Historial de acciones (asignada, reasignada, liberada, cambios de estado) para el Registro de incidencias
--  · El usuario ve quién lleva su incidencia y quién la resolvió; el historial completo solo lo ve el personal
-- ════════════════════════════════════════════════════════════════════

alter table public.incidencias add column if not exists asignado_a      uuid references public.profiles(id) on delete set null;
alter table public.incidencias add column if not exists asignado_nombre text;
alter table public.incidencias add column if not exists asignado_at     timestamptz;
alter table public.incidencias add column if not exists cerrado_por     uuid references public.profiles(id) on delete set null;
alter table public.incidencias add column if not exists cerrado_nombre  text;
alter table public.incidencias add column if not exists cerrado_at      timestamptz;
create index if not exists incidencias_asig_idx on public.incidencias(asignado_a) where asignado_a is not null;

-- Historial (solo lo escribe el servidor; lo lee el personal)
create table if not exists public.incidencia_hist (
  id            bigint generated always as identity primary key,
  incidencia_id bigint not null references public.incidencias(id) on delete cascade,
  created_at    timestamptz not null default now(),
  user_id       uuid,
  nombre        text,
  accion        text not null check (accion in ('asignada','reasignada','liberada','estado')),
  detalle       text
);
create index if not exists incidencia_hist_inc_idx on public.incidencia_hist(incidencia_id, id);
alter table public.incidencia_hist enable row level security;
drop policy if exists hist_select on public.incidencia_hist;
create policy hist_select on public.incidencia_hist for select to authenticated using (public.is_staff());
revoke all on public.incidencia_hist from anon, authenticated;
grant select on public.incidencia_hist to authenticated;

create or replace function public._nombre_de(u uuid) returns text
language sql stable security definer set search_path = public as
$$ select coalesce(nullif(nombre, ''), email) from public.profiles where id = u $$;
revoke all on function public._nombre_de(uuid) from public, anon, authenticated;

-- Actualización: el servidor controla asignación y cierre (no se pueden falsificar desde la web)
create or replace function public.incidencias_before_upd() returns trigger
language plpgsql security definer set search_path = public as $$
declare yo text := public._nombre_de(auth.uid());
begin
  if public.is_staff() and not public.is_admin() then
    new.asunto := old.asunto; new.categoria := old.categoria; new.modelo := old.modelo; new.num_serie := old.num_serie;
    new.descripcion := old.descripcion; new.user_id := old.user_id; new.user_email := old.user_email;
    new.distribuidor := old.distribuidor; new.created_at := old.created_at; new.reabierta_de := old.reabierta_de;
  end if;
  if coalesce(current_setting('portal.asig', true), '') <> '1' then
    new.asignado_a := old.asignado_a; new.asignado_nombre := old.asignado_nombre; new.asignado_at := old.asignado_at;
  end if;
  new.cerrado_por := old.cerrado_por; new.cerrado_nombre := old.cerrado_nombre; new.cerrado_at := old.cerrado_at;
  if new.estado is distinct from old.estado then
    insert into public.incidencia_hist(incidencia_id, user_id, nombre, accion, detalle)
      values (new.id, auth.uid(), yo, 'estado', old.estado || ' → ' || new.estado);
    if new.estado = 'Resuelto' then
      new.cerrado_por := auth.uid(); new.cerrado_nombre := yo; new.cerrado_at := now();
      if new.asignado_a is null and public.is_staff() then          -- quien la resuelve se queda como responsable
        new.asignado_a := auth.uid(); new.asignado_nombre := yo; new.asignado_at := now();
        insert into public.incidencia_hist(incidencia_id, user_id, nombre, accion, detalle)
          values (new.id, auth.uid(), yo, 'asignada', 'Al resolverla');
      end if;
    elsif old.estado = 'Resuelto' then
      new.cerrado_por := null; new.cerrado_nombre := null; new.cerrado_at := null;
    end if;
  end if;
  new.updated_at := now();
  return new;
end $$;

-- Asignar / liberar / reasignar (atómico: si dos la toman a la vez, solo una gana)
create or replace function public.incidencia_asignar(p_id bigint, p_a uuid default auth.uid()) returns void
language plpgsql security definer set search_path = public as $$
declare i record; yo uuid := auth.uid(); nm text;
begin
  if not public.is_staff() then raise exception 'Solo el personal puede asignar incidencias'; end if;
  select * into i from public.incidencias where id = p_id for update;
  if not found then raise exception 'Incidencia no encontrada'; end if;
  if i.estado = 'Resuelto' then raise exception 'La incidencia ya está resuelta'; end if;
  perform set_config('portal.asig', '1', true);
  if p_a is null then                                        -- liberar
    if i.asignado_a is null then return; end if;
    if i.asignado_a <> yo and not public.is_admin() then raise exception 'Solo quien la lleva o un administrador puede liberarla'; end if;
    update public.incidencias set asignado_a = null, asignado_nombre = null, asignado_at = null where id = p_id;
    insert into public.incidencia_hist(incidencia_id, user_id, nombre, accion, detalle)
      values (p_id, yo, public._nombre_de(yo), 'liberada', 'Estaba con ' || coalesce(i.asignado_nombre, '—'));
  else
    if not public._es_personal(p_a) then raise exception 'Solo se puede asignar a personal de soporte'; end if;
    if p_a <> yo and not public.is_admin() then raise exception 'Solo un administrador puede asignar a otra persona'; end if;
    if i.asignado_a = p_a then return; end if;
    if i.asignado_a is not null and i.asignado_a <> yo and not public.is_admin() then
      raise exception 'Ya la lleva %', coalesce(i.asignado_nombre, 'otra persona');
    end if;
    nm := public._nombre_de(p_a);
    update public.incidencias set asignado_a = p_a, asignado_nombre = nm, asignado_at = now() where id = p_id;
    insert into public.incidencia_hist(incidencia_id, user_id, nombre, accion, detalle)
      values (p_id, yo, public._nombre_de(yo), case when i.asignado_a is null then 'asignada' else 'reasignada' end,
              case when i.asignado_a is null then nm else coalesce(i.asignado_nombre, '—') || ' → ' || nm end);
  end if;
  perform set_config('portal.asig', '', true);
end $$;
revoke all on function public.incidencia_asignar(bigint, uuid) from public, anon;
grant execute on function public.incidencia_asignar(bigint, uuid) to authenticated;

-- Lista de personal para el desplegable «Asignar a…»
create or replace function public.incidencias_personal() returns jsonb
language sql stable security definer set search_path = public as $$
  select case when public.is_staff() then coalesce((select jsonb_agg(jsonb_build_object('id', id, 'nombre', coalesce(nullif(nombre, ''), email), 'rol', role) order by coalesce(nullif(nombre, ''), email))
    from public.profiles where role in ('owner','admin','tech') and status = 'approved'), '[]'::jsonb) else '[]'::jsonb end $$;
revoke all on function public.incidencias_personal() from public, anon;
grant execute on function public.incidencias_personal() to authenticated;

-- Si el personal responde (mensaje visible) a una incidencia sin responsable, se la queda
create or replace function public.incmsgs_before_ins() returns trigger
language plpgsql security definer set search_path = public as $$
declare st text; ult boolean; yo text;
begin
  new.user_id := auth.uid();
  new.es_admin := public.is_staff();
  new.interna := coalesce(new.interna, false) and public.is_staff();
  yo := (select coalesce(nullif(nombre,''), email) from public.profiles where id = auth.uid());
  new.autor := yo;
  select estado into st from public.incidencias where id = new.incidencia_id;
  if not public.is_staff() then
    if st in ('Resuelto') then raise exception 'La incidencia está cerrada: reábrela para continuar'; end if;
    select m.es_admin into ult from public.incidencia_msgs m
      where m.incidencia_id = new.incidencia_id and not coalesce(m.interna, false)
      order by m.created_at desc, m.id desc limit 1;
    if ult is distinct from true then raise exception 'Debes esperar la respuesta de Soporte antes de escribir de nuevo'; end if;
    update public.incidencias set updated_at = now(), estado = 'Pendiente' where id = new.incidencia_id;
  else
    perform set_config('portal.asig', '1', true);
    update public.incidencias set updated_at = now(),
      asignado_a      = case when new.interna or asignado_a is not null or estado = 'Resuelto' then asignado_a else auth.uid() end,
      asignado_nombre = case when new.interna or asignado_a is not null or estado = 'Resuelto' then asignado_nombre else yo end,
      asignado_at     = case when new.interna or asignado_a is not null or estado = 'Resuelto' then asignado_at else now() end
    where id = new.incidencia_id;
    perform set_config('portal.asig', '', true);
    if not new.interna and exists(select 1 from public.incidencias where id = new.incidencia_id and asignado_a = auth.uid() and asignado_at > now() - interval '2 seconds') then
      insert into public.incidencia_hist(incidencia_id, user_id, nombre, accion, detalle)
        values (new.incidencia_id, auth.uid(), yo, 'asignada', 'Al responder');
    end if;
  end if;
  return new;
end $$;


-- ╔═══════════════════════════════════════════════════════════════════╗
-- ║ PARTE 12/21 · supabase_chat.sql
-- ║ Chat v1 (base)
-- ╚═══════════════════════════════════════════════════════════════════╝
-- ════════════════════════════════════════════════════════════════════
--  PORTAL DE SOPORTE · CHAT DE AYUDA (distribuidor ↔ Soporte)
--  Ejecutar en Supabase > SQL Editor (se puede repetir sin problema). Requiere supabase_roles.sql.
--  · Un único chat continuo por cuenta de distribuidor; Soporte lo cierra y queda el historial.
--  · Responden los administradores (se muestra su nombre). Los técnicos hablan con los administradores igual que un distribuidor.
--  · Solo se ven el propio usuario y los administradores.
-- ════════════════════════════════════════════════════════════════════

create table if not exists public.chat_hilos (
  user_id      uuid primary key references auth.users(id) on delete cascade,
  distribuidor text, user_email text, user_nombre text,
  estado       text not null default 'Sin atender' check (estado in ('Sin atender','Atendido','Cerrado')),
  updated_at   timestamptz not null default now(),
  ultimo_texto text, ultimo_es_soporte boolean not null default false,
  visto_cliente_at timestamptz not null default now()
);
alter table public.chat_hilos add column if not exists rol text;
create table if not exists public.chat_msgs (
  id         bigint generated always as identity primary key,
  created_at timestamptz not null default now(),
  hilo_user  uuid not null references public.chat_hilos(user_id) on delete cascade,
  autor_id   uuid default auth.uid(),
  autor      text,
  es_soporte boolean not null default false,
  tipo       text not null default 'msg' check (tipo in ('msg','cierre')),
  texto      text not null check (char_length(texto) between 1 and 4000),
  adj_path   text check (char_length(adj_path) <= 400),
  adj_nombre text check (char_length(adj_nombre) <= 200),
  adj_mime   text check (char_length(adj_mime) <= 150),
  adj_size   bigint check (adj_size is null or adj_size between 1 and 5242880)
);
create index if not exists chat_msgs_hilo_idx on public.chat_msgs(hilo_user, id desc);

create table if not exists public.soporte_presencia (
  user_id uuid primary key references auth.users(id) on delete cascade, nombre text, ts timestamptz not null default now());
alter table public.soporte_presencia enable row level security;   -- sin políticas: solo vía funciones

create or replace function public.chat_before_ins() returns trigger
language plpgsql security definer set search_path = public as $$
declare p record;
begin
  select email, nombre, distribuidor, role into p from public.profiles where id = auth.uid();
  new.autor_id := auth.uid();
  new.autor := coalesce(nullif(p.nombre, ''), p.email);
  if public.is_admin() then
    new.es_soporte := true;
    if not exists(select 1 from public.chat_hilos where user_id = new.hilo_user) then raise exception 'Conversación no encontrada'; end if;
    if coalesce(current_setting('portal.chat_cierre', true), '') <> '1' then new.tipo := 'msg'; end if;
  else
    if not public.is_approved() then raise exception 'Cuenta no aprobada'; end if;
    if (select count(*) from public.chat_msgs where hilo_user = auth.uid() and created_at > now() - interval '1 minute') >= 20 then
      raise exception 'Demasiados mensajes seguidos: espera un momento';
    end if;
    new.hilo_user := auth.uid(); new.es_soporte := false; new.tipo := 'msg';
    insert into public.chat_hilos(user_id, distribuidor, user_email, user_nombre, rol)
    values (auth.uid(), p.distribuidor, p.email, p.nombre, p.role)
    on conflict (user_id) do update set distribuidor = excluded.distribuidor, user_email = excluded.user_email, user_nombre = excluded.user_nombre, rol = excluded.rol;
    if new.adj_path is not null and split_part(new.adj_path, '/', 1) <> auth.uid()::text then raise exception 'Ruta de archivo no válida'; end if;
  end if;
  update public.chat_hilos set updated_at = now(), ultimo_texto = left(new.texto, 120), ultimo_es_soporte = new.es_soporte,
    estado = case when new.tipo = 'cierre' then 'Cerrado' when new.es_soporte then 'Atendido' else 'Sin atender' end,
    visto_cliente_at = case when new.es_soporte then visto_cliente_at else now() end
  where user_id = new.hilo_user;
  return new;
end $$;
drop trigger if exists chat_bi on public.chat_msgs;
create trigger chat_bi before insert on public.chat_msgs for each row execute function public.chat_before_ins();

alter table public.chat_hilos enable row level security;
alter table public.chat_msgs  enable row level security;
drop policy if exists chh_select on public.chat_hilos; drop policy if exists chh_delete on public.chat_hilos;
drop policy if exists chm_select on public.chat_msgs;  drop policy if exists chm_insert on public.chat_msgs;
create policy chh_select on public.chat_hilos for select to authenticated using (public.is_admin() or (user_id = auth.uid() and public.is_approved()));
create policy chh_delete on public.chat_hilos for delete to authenticated using (public.is_owner());
create policy chm_select on public.chat_msgs for select to authenticated using (public.is_admin() or (hilo_user = auth.uid() and public.is_approved()));
create policy chm_insert on public.chat_msgs for insert to authenticated with check (public.is_admin() or (hilo_user = auth.uid() and public.is_approved()));
revoke all on public.chat_hilos, public.chat_msgs from anon;
grant select, delete on public.chat_hilos to authenticated;
grant select, insert on public.chat_msgs to authenticated;

-- Cerrar la conversación (personal)
create or replace function public.chat_cerrar(p_user uuid) returns void
language plpgsql security definer set search_path = public as $$
declare n text;
begin
  if not public.is_admin() then raise exception 'Sin permiso'; end if;
  select coalesce(nullif(nombre, ''), email) into n from public.profiles where id = auth.uid();
  perform set_config('portal.chat_cierre', '1', true);
  insert into public.chat_msgs(hilo_user, tipo, texto) values (p_user, 'cierre', 'Conversación cerrada por ' || n);
  perform set_config('portal.chat_cierre', '', true);
end $$;
-- El distribuidor ha visto los mensajes
create or replace function public.chat_marcar_visto() returns void
language sql security definer set search_path = public as
$$ update public.chat_hilos set visto_cliente_at = now() where user_id = auth.uid() $$;
-- Mensajes de Soporte sin leer (distribuidor)
create or replace function public.chat_nuevas() returns integer
language sql stable security definer set search_path = public as
$$ select count(*)::int from public.chat_msgs m join public.chat_hilos h on h.user_id = m.hilo_user
   where m.hilo_user = auth.uid() and m.es_soporte and m.tipo = 'msg' and m.created_at > h.visto_cliente_at and public.is_approved() $$;
-- Presencia del personal: «Soporte en línea»
create or replace function public.soporte_latido() returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then return; end if;
  insert into public.soporte_presencia(user_id, nombre, ts)
  values (auth.uid(), (select coalesce(nullif(nombre, ''), email) from public.profiles where id = auth.uid()), now())
  on conflict (user_id) do update set ts = now(), nombre = excluded.nombre;
end $$;
create or replace function public.soporte_en_linea() returns jsonb
language sql stable security definer set search_path = public as
$$ select case when public.is_approved() then coalesce((select jsonb_agg(split_part(nombre, ' ', 1) order by nombre) from public.soporte_presencia where ts > now() - interval '3 minutes'), '[]'::jsonb) else '[]'::jsonb end $$;
revoke all on function public.chat_cerrar(uuid), public.chat_marcar_visto(), public.chat_nuevas(), public.soporte_latido(), public.soporte_en_linea() from public, anon;
grant execute on function public.chat_cerrar(uuid), public.chat_marcar_visto(), public.chat_nuevas(), public.soporte_latido(), public.soporte_en_linea() to authenticated;

-- ADJUNTOS: bucket privado «chat» (carpeta = id del distribuidor)
insert into storage.buckets (id, name, public, file_size_limit) values ('chat', 'chat', false, 5242880)
on conflict (id) do update set public = false, file_size_limit = 5242880;
drop policy if exists chat_files_select on storage.objects; drop policy if exists chat_files_insert on storage.objects; drop policy if exists chat_files_delete on storage.objects;
create policy chat_files_select on storage.objects for select to authenticated
  using (bucket_id = 'chat' and (public.is_admin() or (split_part(name, '/', 1) = auth.uid()::text and public.is_approved())));
create policy chat_files_insert on storage.objects for insert to authenticated
  with check (bucket_id = 'chat' and (public.is_admin() or (split_part(name, '/', 1) = auth.uid()::text and public.is_approved())));
create policy chat_files_delete on storage.objects for delete to authenticated using (bucket_id = 'chat' and public.is_owner());


-- ╔═══════════════════════════════════════════════════════════════════╗
-- ║ PARTE 13/21 · supabase_chat2.sql
-- ║ Chat v2 (conversaciones 1 a 1)
-- ╚═══════════════════════════════════════════════════════════════════╝
-- ════════════════════════════════════════════════════════════════════
--  PORTAL DE SOPORTE · CHAT v2 (conversaciones 1 a 1 entre cuentas)
--  Ejecutar en Supabase > SQL Editor (se puede repetir sin problema).
--  Requiere supabase_roles.sql (is_staff, is_admin, is_approved) y supabase_departamentos.sql.
--  Reglas:
--   · Administrador y Empleado: pueden escribir a cualquier cuenta aprobada, esté en línea o no (el mensaje queda guardado).
--   · Usuario: solo puede hablar con personal (empleados/administradores) que esté EN LÍNEA; no ve su rol ni puede hablar con otros usuarios.
--   · «En línea» = la web de esa cuenta ha enviado señal en los últimos 3 minutos.
--  El chat anterior (chat_hilos / chat_msgs) queda sin usar.
-- ════════════════════════════════════════════════════════════════════

-- Presencia (todas las cuentas aprobadas envían un latido mientras tienen el portal abierto)
create table if not exists public.chat_presencia (
  user_id uuid primary key references auth.users(id) on delete cascade,
  ts timestamptz not null default now());
alter table public.chat_presencia enable row level security;   -- sin políticas: solo vía funciones

create or replace function public.portal_latido() returns void
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or not public.is_approved() then return; end if;
  insert into public.chat_presencia(user_id, ts) values (auth.uid(), now())
  on conflict (user_id) do update set ts = now();
end $$;
create or replace function public._en_linea(u uuid) returns boolean
language sql stable security definer set search_path = public as
$$ select exists(select 1 from public.chat_presencia where user_id = u and ts > now() - interval '3 minutes') $$;

-- Conversaciones y mensajes
create table if not exists public.chat_conv (
  id bigint generated always as identity primary key,
  a uuid not null references auth.users(id) on delete cascade,
  b uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  ultimo_texto text, ultimo_autor uuid,
  a_visto_at timestamptz not null default now(),
  b_visto_at timestamptz not null default now(),
  check (a < b), unique (a, b));
create table if not exists public.chat_mensajes (
  id bigint generated always as identity primary key,
  conv_id bigint not null references public.chat_conv(id) on delete cascade,
  created_at timestamptz not null default now(),
  autor_id uuid default auth.uid(),
  texto text not null check (char_length(texto) between 1 and 4000),
  adj_path text check (char_length(adj_path) <= 400),
  adj_nombre text check (char_length(adj_nombre) <= 200),
  adj_mime text check (char_length(adj_mime) <= 150),
  adj_size bigint check (adj_size is null or adj_size between 1 and 5242880));
create index if not exists chat_mensajes_conv_idx on public.chat_mensajes(conv_id, id desc);

create or replace function public._es_personal(u uuid) returns boolean
language sql stable security definer set search_path = public as
$$ select exists(select 1 from public.profiles where id = u and role in ('owner','admin','tech') and status = 'approved') $$;

create or replace function public.chat_msj_bi() returns trigger
language plpgsql security definer set search_path = public as $$
declare c record; otro uuid; mi_rol text;
begin
  if auth.uid() is null or not public.is_approved() then raise exception 'Cuenta no aprobada'; end if;
  select * into c from public.chat_conv where id = new.conv_id;
  if not found or auth.uid() not in (c.a, c.b) then raise exception 'Conversación no encontrada'; end if;
  otro := case when c.a = auth.uid() then c.b else c.a end;
  select role into mi_rol from public.profiles where id = auth.uid();
  if mi_rol = 'user' then
    if not public._es_personal(otro) then raise exception 'Solo puedes hablar con el personal de soporte'; end if;
    if not public._en_linea(otro) then raise exception 'Esa persona no está en línea ahora: no se puede enviar el mensaje'; end if;
  end if;
  if (select count(*) from public.chat_mensajes where autor_id = auth.uid() and created_at > now() - interval '1 minute') >= 20 then
    raise exception 'Demasiados mensajes seguidos: espera un momento';
  end if;
  if new.adj_path is not null and split_part(new.adj_path, '/', 1) <> new.conv_id::text then raise exception 'Ruta de archivo no válida'; end if;
  new.autor_id := auth.uid();
  update public.chat_conv set updated_at = now(), ultimo_texto = left(new.texto, 120), ultimo_autor = auth.uid(),
    a_visto_at = case when a = auth.uid() then now() else a_visto_at end,
    b_visto_at = case when b = auth.uid() then now() else b_visto_at end
  where id = new.conv_id;
  return new;
end $$;
drop trigger if exists chat_msj_bi_t on public.chat_mensajes;
create trigger chat_msj_bi_t before insert on public.chat_mensajes for each row execute function public.chat_msj_bi();

alter table public.chat_conv enable row level security;
alter table public.chat_mensajes enable row level security;
drop policy if exists cc_select on public.chat_conv;
drop policy if exists cm_select on public.chat_mensajes; drop policy if exists cm_insert on public.chat_mensajes;
create policy cc_select on public.chat_conv for select to authenticated using (auth.uid() in (a, b) and public.is_approved());
create policy cm_select on public.chat_mensajes for select to authenticated
  using (public.is_approved() and exists(select 1 from public.chat_conv c where c.id = conv_id and auth.uid() in (c.a, c.b)));
create policy cm_insert on public.chat_mensajes for insert to authenticated
  with check (public.is_approved() and exists(select 1 from public.chat_conv c where c.id = conv_id and auth.uid() in (c.a, c.b)));
revoke all on public.chat_conv, public.chat_mensajes from anon;
revoke all on public.chat_conv, public.chat_mensajes from authenticated;
grant select on public.chat_conv to authenticated;
grant select, insert on public.chat_mensajes to authenticated;

-- Abrir (o recuperar) la conversación con otra cuenta
create or replace function public.chat_abrir(p_otro uuid) returns bigint
language plpgsql security definer set search_path = public as $$
declare mi_rol text; cid bigint;
begin
  if auth.uid() is null or not public.is_approved() then raise exception 'Cuenta no aprobada'; end if;
  if p_otro = auth.uid() then raise exception 'No puedes chatear contigo mismo'; end if;
  if not exists(select 1 from public.profiles where id = p_otro and status = 'approved') then raise exception 'Cuenta no disponible'; end if;
  select role into mi_rol from public.profiles where id = auth.uid();
  if mi_rol = 'user' and not public._es_personal(p_otro) then raise exception 'Solo puedes hablar con el personal de soporte'; end if;
  insert into public.chat_conv(a, b) values (least(auth.uid(), p_otro), greatest(auth.uid(), p_otro)) on conflict (a, b) do nothing;
  select id into cid from public.chat_conv where a = least(auth.uid(), p_otro) and b = greatest(auth.uid(), p_otro);
  return cid;
end $$;

-- Contactos: el personal ve a todas las cuentas; el usuario SOLO al personal que está en línea (sin rol ni correo)
create or replace function public.chat_contactos() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if auth.uid() is null or not public.is_approved() then return '[]'::jsonb; end if;
  if public.is_staff() then
    return coalesce((select jsonb_agg(jsonb_build_object('id', p.id,
        'nombre', coalesce(nullif(p.nombre, ''), split_part(p.email, '@', 1)), 'email', p.email,
        'empresa', coalesce(nullif(p.distribuidor, ''), p.empresa), 'departamento', p.departamento, 'rol', p.role,
        'en_linea', public._en_linea(p.id)) order by public._en_linea(p.id) desc, p.nombre)
      from public.profiles p where p.status = 'approved' and p.id <> auth.uid()), '[]'::jsonb);
  end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', p.id,
        'nombre', coalesce(nullif(p.nombre, ''), split_part(p.email, '@', 1)), 'departamento', p.departamento, 'en_linea', true) order by p.nombre)
      from public.profiles p where p.status = 'approved' and p.role in ('owner','admin','tech') and p.id <> auth.uid() and public._en_linea(p.id)), '[]'::jsonb);
end $$;

-- Mis conversaciones (con datos de la otra persona; el usuario no ve el rol ni el correo del personal)
create or replace function public.chat_conversaciones() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare st boolean := public.is_staff();
begin
  if auth.uid() is null or not public.is_approved() then return '[]'::jsonb; end if;
  return coalesce((select jsonb_agg(x order by (x->>'updated_at') desc) from (
    select jsonb_build_object('id', c.id, 'otro', o.id,
      'nombre', coalesce(nullif(o.nombre, ''), split_part(o.email, '@', 1)),
      'departamento', o.departamento,
      'email', case when st then o.email end, 'rol', case when st then o.role end,
      'empresa', case when st then coalesce(nullif(o.distribuidor, ''), o.empresa) end,
      'en_linea', public._en_linea(o.id), 'updated_at', c.updated_at, 'ultimo_texto', c.ultimo_texto,
      'mio', c.ultimo_autor = auth.uid(),
      'sin_leer', (c.ultimo_autor is not null and c.ultimo_autor <> auth.uid()
                   and c.updated_at > case when c.a = auth.uid() then c.a_visto_at else c.b_visto_at end)) as x
    from public.chat_conv c join public.profiles o on o.id = case when c.a = auth.uid() then c.b else c.a end
    where auth.uid() in (c.a, c.b)) t), '[]'::jsonb);
end $$;

create or replace function public.chat_marcar_visto(p_conv bigint) returns void
language sql security definer set search_path = public as
$$ update public.chat_conv set a_visto_at = case when a = auth.uid() then now() else a_visto_at end,
                               b_visto_at = case when b = auth.uid() then now() else b_visto_at end
   where id = p_conv and auth.uid() in (a, b) $$;

-- Nº de conversaciones con mensajes sin leer (insignia del botón de ayuda y avisos de la portada)
create or replace function public.chat_nuevas() returns integer
language sql stable security definer set search_path = public as
$$ select count(*)::int from public.chat_conv c
   where auth.uid() in (c.a, c.b) and public.is_approved() and c.ultimo_autor is not null and c.ultimo_autor <> auth.uid()
     and c.updated_at > case when c.a = auth.uid() then c.a_visto_at else c.b_visto_at end $$;

revoke all on function public.portal_latido(), public._en_linea(uuid), public._es_personal(uuid), public.chat_abrir(uuid), public.chat_contactos(),
  public.chat_conversaciones(), public.chat_marcar_visto(bigint), public.chat_nuevas() from public, anon;
grant execute on function public.portal_latido(), public.chat_abrir(uuid), public.chat_contactos(),
  public.chat_conversaciones(), public.chat_marcar_visto(bigint), public.chat_nuevas() to authenticated;

-- ADJUNTOS: bucket privado «chat»; carpeta = id de la conversación (solo la ven sus dos participantes)
insert into storage.buckets (id, name, public, file_size_limit) values ('chat', 'chat', false, 5242880)
on conflict (id) do update set public = false, file_size_limit = 5242880;
drop policy if exists chat_files_select on storage.objects; drop policy if exists chat_files_insert on storage.objects; drop policy if exists chat_files_delete on storage.objects;
create policy chat_files_select on storage.objects for select to authenticated
  using (bucket_id = 'chat' and public.is_approved() and case when split_part(name, '/', 1) ~ '^[0-9]+$' then
    exists(select 1 from public.chat_conv c where c.id = split_part(name, '/', 1)::bigint and auth.uid() in (c.a, c.b)) else false end);
create policy chat_files_insert on storage.objects for insert to authenticated
  with check (bucket_id = 'chat' and public.is_approved() and case when split_part(name, '/', 1) ~ '^[0-9]+$' then
    exists(select 1 from public.chat_conv c where c.id = split_part(name, '/', 1)::bigint and auth.uid() in (c.a, c.b)) else false end);
create policy chat_files_delete on storage.objects for delete to authenticated using (bucket_id = 'chat' and public.is_owner());


-- ╔═══════════════════════════════════════════════════════════════════╗
-- ║ PARTE 14/21 · supabase_chat3.sql
-- ║ Chat v3
-- ╚═══════════════════════════════════════════════════════════════════╝
-- ════════════════════════════════════════════════════════════════════
--  CHAT v3 · borrar conversaciones (libera espacio) y notas de voz
--  Ejecutar en Supabase → SQL Editor DESPUÉS de supabase_chat2.sql (repetible).
--  · Cualquiera de los dos participantes puede borrar la conversación COMPLETA
--    (mensajes + archivos adjuntos + notas de voz). Se borra para ambos.
-- ════════════════════════════════════════════════════════════════════

-- 1) Borrar la conversación: mensajes en cascada
create or replace function public.chat_borrar(p_conv bigint) returns void
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or not public.is_approved() then raise exception 'Cuenta no aprobada'; end if;
  if not exists(select 1 from public.chat_conv where id = p_conv and auth.uid() in (a, b)) then
    raise exception 'Conversación no encontrada';
  end if;
  delete from public.chat_conv where id = p_conv;       -- chat_mensajes se borra en cascada
end $$;
revoke all on function public.chat_borrar(bigint) from public, anon;
grant execute on function public.chat_borrar(bigint) to authenticated;

-- 2) Los participantes pueden borrar los archivos de SU conversación (antes solo el principal)
drop policy if exists chat_files_delete on storage.objects;
create policy chat_files_delete on storage.objects for delete to authenticated
  using (bucket_id = 'chat' and public.is_approved() and case when split_part(name, '/', 1) ~ '^[0-9]+$' then
    exists(select 1 from public.chat_conv c where c.id = split_part(name, '/', 1)::bigint and auth.uid() in (c.a, c.b)) else false end);


-- ╔═══════════════════════════════════════════════════════════════════╗
-- ║ PARTE 15/21 · supabase_chat4.sql
-- ║ Chat v4 (estado Disponible / No molestar / Invisible)
-- ╚═══════════════════════════════════════════════════════════════════╝
-- ════════════════════════════════════════════════════════════════════
--  PORTAL DE SOPORTE · CHAT v4 · Estado de presencia (Disponible / No molestar / Invisible)
--  Ejecutar en Supabase > SQL Editor DESPUÉS de supabase_chat3.sql (se puede repetir sin problema).
--   · Disponible  → piloto verde (si el portal está abierto).
--   · No molestar → piloto rojo; las notificaciones y sonidos se silencian en tu navegador.
--   · Invisible   → los demás te ven desconectado (gris) y los usuarios no pueden escribirte.
-- ════════════════════════════════════════════════════════════════════
alter table public.chat_presencia add column if not exists estado text not null default 'auto';
alter table public.chat_presencia drop constraint if exists chat_presencia_estado_chk;
alter table public.chat_presencia add constraint chat_presencia_estado_chk check (estado in ('auto','no_molestar','invisible'));

create or replace function public.chat_estado_set(p_estado text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or not public.is_approved() then return; end if;
  if p_estado not in ('auto','no_molestar','invisible') then raise exception 'Estado no válido'; end if;
  insert into public.chat_presencia(user_id, ts, estado) values (auth.uid(), now(), p_estado)
  on conflict (user_id) do update set estado = excluded.estado, ts = now();
end $$;

create or replace function public.chat_estado_get() returns text
language sql stable security definer set search_path = public as
$$ select coalesce((select estado from public.chat_presencia where user_id = auth.uid()), 'auto') $$;

-- «En línea» = señal reciente y no invisible
create or replace function public._en_linea(u uuid) returns boolean
language sql stable security definer set search_path = public as
$$ select exists(select 1 from public.chat_presencia where user_id = u and ts > now() - interval '3 minutes' and estado <> 'invisible') $$;

-- Color del piloto: 'on' (verde), 'dnd' (rojo), 'off' (gris)
create or replace function public._piloto(u uuid) returns text
language sql stable security definer set search_path = public as
$$ select coalesce((select case when ts <= now() - interval '3 minutes' or estado = 'invisible' then 'off'
                                when estado = 'no_molestar' then 'dnd' else 'on' end
                    from public.chat_presencia where user_id = u), 'off') $$;

-- Contactos y conversaciones con el campo «piloto»
create or replace function public.chat_contactos() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if auth.uid() is null or not public.is_approved() then return '[]'::jsonb; end if;
  if public.is_staff() then
    return coalesce((select jsonb_agg(jsonb_build_object('id', p.id,
        'nombre', coalesce(nullif(p.nombre, ''), split_part(p.email, '@', 1)), 'email', p.email,
        'empresa', coalesce(nullif(p.distribuidor, ''), p.empresa), 'departamento', p.departamento, 'rol', p.role,
        'en_linea', public._en_linea(p.id), 'piloto', public._piloto(p.id)) order by public._en_linea(p.id) desc, p.nombre)
      from public.profiles p where p.status = 'approved' and p.id <> auth.uid()), '[]'::jsonb);
  end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', p.id,
        'nombre', coalesce(nullif(p.nombre, ''), split_part(p.email, '@', 1)), 'departamento', p.departamento, 'en_linea', true, 'piloto', public._piloto(p.id)) order by p.nombre)
      from public.profiles p where p.status = 'approved' and p.role in ('owner','admin','tech') and p.id <> auth.uid() and public._en_linea(p.id)), '[]'::jsonb);
end $$;

create or replace function public.chat_conversaciones() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare st boolean := public.is_staff();
begin
  if auth.uid() is null or not public.is_approved() then return '[]'::jsonb; end if;
  return coalesce((select jsonb_agg(x order by (x->>'updated_at') desc) from (
    select jsonb_build_object('id', c.id, 'otro', o.id,
      'nombre', coalesce(nullif(o.nombre, ''), split_part(o.email, '@', 1)),
      'departamento', o.departamento,
      'email', case when st then o.email end, 'rol', case when st then o.role end,
      'empresa', case when st then coalesce(nullif(o.distribuidor, ''), o.empresa) end,
      'en_linea', public._en_linea(o.id), 'piloto', public._piloto(o.id), 'updated_at', c.updated_at, 'ultimo_texto', c.ultimo_texto,
      'mio', c.ultimo_autor = auth.uid(),
      'sin_leer', (c.ultimo_autor is not null and c.ultimo_autor <> auth.uid()
                   and c.updated_at > case when c.a = auth.uid() then c.a_visto_at else c.b_visto_at end)) as x
    from public.chat_conv c join public.profiles o on o.id = case when c.a = auth.uid() then c.b else c.a end
    where auth.uid() in (c.a, c.b)) t), '[]'::jsonb);
end $$;

revoke all on function public.chat_estado_set(text), public.chat_estado_get(), public._piloto(uuid) from public, anon;
grant execute on function public.chat_estado_set(text), public.chat_estado_get() to authenticated;


-- ╔═══════════════════════════════════════════════════════════════════╗
-- ║ PARTE 16/21 · supabase_chat5.sql
-- ║ Chat v5 (contador de no leídos)
-- ╚═══════════════════════════════════════════════════════════════════╝
-- ════════════════════════════════════════════════════════════════════
--  PORTAL DE SOPORTE · CHAT v5 · contador de mensajes sin leer por conversación (estilo WhatsApp)
--  Ejecutar en Supabase > SQL Editor (se puede repetir sin problema). Requiere supabase_chat4.sql.
-- ════════════════════════════════════════════════════════════════════
create or replace function public.chat_conversaciones() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare st boolean := public.is_staff();
begin
  if auth.uid() is null or not public.is_approved() then return '[]'::jsonb; end if;
  return coalesce((select jsonb_agg(x order by (x->>'updated_at') desc) from (
    select jsonb_build_object('id', c.id, 'otro', o.id,
      'nombre', coalesce(nullif(o.nombre, ''), split_part(o.email, '@', 1)),
      'departamento', o.departamento,
      'email', case when st then o.email end, 'rol', case when st then o.role end,
      'empresa', case when st then coalesce(nullif(o.distribuidor, ''), o.empresa) end,
      'en_linea', public._en_linea(o.id), 'piloto', public._piloto(o.id), 'updated_at', c.updated_at, 'ultimo_texto', c.ultimo_texto,
      'mio', c.ultimo_autor = auth.uid(),
      'no_leidos', (select count(*) from public.chat_mensajes m where m.conv_id = c.id and m.autor_id is distinct from auth.uid()
                    and m.created_at > case when c.a = auth.uid() then c.a_visto_at else c.b_visto_at end),
      'sin_leer', (c.ultimo_autor is not null and c.ultimo_autor <> auth.uid()
                   and c.updated_at > case when c.a = auth.uid() then c.a_visto_at else c.b_visto_at end)) as x
    from public.chat_conv c join public.profiles o on o.id = case when c.a = auth.uid() then c.b else c.a end
    where auth.uid() in (c.a, c.b)) t), '[]'::jsonb);
end $$;


-- ╔═══════════════════════════════════════════════════════════════════╗
-- ║ PARTE 17/21 · supabase_avisos.sql
-- ║ Avisos del panel de inicio, avisos por email (pg_net) y resumen_portal()
-- ╚═══════════════════════════════════════════════════════════════════╝
-- ════════════════════════════════════════════════════════════════════
--  PORTAL DE SOPORTE · AVISOS POR EMAIL + RESUMEN DEL PANEL DE INICIO
--  Ejecutar UNA vez en Supabase > SQL Editor (se puede repetir sin problema).
--  Requiere haber ejecutado antes supabase_roles.sql.
--  Después, el ★ administrador principal configura el servicio de correo desde
--  el portal: tarjeta «Avisos por email».
-- ════════════════════════════════════════════════════════════════════

create extension if not exists pg_net;      -- envío HTTP asíncrono desde la base de datos

-- 1) CONFIGURACIÓN (nadie la lee directamente: solo las funciones de abajo) ──
create table if not exists public.portal_config (
  id   int primary key default 1 check (id = 1),
  data jsonb not null default '{}'::jsonb
);
alter table public.portal_config enable row level security;     -- sin políticas = cerrada
revoke all on public.portal_config from anon, authenticated;
insert into public.portal_config(id, data) values (1, '{}'::jsonb) on conflict (id) do nothing;

create or replace function public._cfg() returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce((select data from public.portal_config where id = 1), '{}'::jsonb);
$$;
revoke all on function public._cfg() from public, anon, authenticated;

-- Lectura para el principal (la clave API NUNCA se devuelve)
create or replace function public.avisos_get() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare c jsonb;
begin
  if not public.is_owner() then raise exception 'Solo el administrador principal'; end if;
  c := public._cfg();
  return (c - 'api_key') || jsonb_build_object('tiene_clave', coalesce(c->>'api_key','') <> '');
end $$;
revoke all on function public.avisos_get() from public, anon;
grant execute on function public.avisos_get() to authenticated;

-- Guardado: si api_key viene vacía se conserva la que ya había
create or replace function public.avisos_set(cfg jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare cur jsonb; nw jsonb;
begin
  if not public.is_owner() then raise exception 'Solo el administrador principal'; end if;
  cur := public._cfg();
  nw := jsonb_build_object(
    'activo',        coalesce((cfg->>'activo')::boolean, (cur->>'activo')::boolean, false),
    'proveedor',     case when coalesce(cfg->>'proveedor', cur->>'proveedor') in ('brevo','resend') then coalesce(cfg->>'proveedor', cur->>'proveedor') else 'brevo' end,
    'from_email',    left(coalesce(cfg->>'from_email', cur->>'from_email', ''), 200),
    'from_name',     left(coalesce(nullif(coalesce(cfg->>'from_name', cur->>'from_name'),''), 'Soporte Grupo Epelsa'), 120),
    'portal_url',    left(coalesce(cfg->>'portal_url', cur->>'portal_url', ''), 300),
    'destinatarios', case when cfg ? 'destinatarios'
                          then coalesce((select jsonb_agg(distinct lower(btrim(x))) from jsonb_array_elements_text(cfg->'destinatarios') x
                                         where x ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$'), '[]'::jsonb)
                          else coalesce(cur->'destinatarios', '[]'::jsonb) end,
    'eventos',       coalesce(cfg->'eventos', cur->'eventos', '{}'::jsonb),
    'api_key',       case when coalesce(cfg->>'api_key','') <> '' then left(cfg->>'api_key', 400) else coalesce(cur->>'api_key','') end
  );
  update public.portal_config set data = nw where id = 1;
  perform public._audit('Avisos', 'Configuración de avisos por email modificada',
          jsonb_build_object('activo', nw->'activo', 'proveedor', nw->'proveedor'));
end $$;
revoke all on function public.avisos_set(jsonb) from public, anon;
grant execute on function public.avisos_set(jsonb) to authenticated;

-- 2) ENVÍO ───────────────────────────────────────────────────────────
create or replace function public._h(t text) returns text
language sql immutable as $$
  select replace(replace(replace(replace(replace(coalesce(t,''),'&','&amp;'),'<','&lt;'),'>','&gt;'),'"','&quot;'),'''','&#39;');
$$;

-- Plantilla sencilla y compatible con todos los clientes de correo
create or replace function public._mail_html(titulo text, cuerpo text, boton text default null) returns text
language plpgsql stable security definer set search_path = public as $$
declare url text := coalesce(public._cfg()->>'portal_url','');
begin
  return '<div style="font-family:Segoe UI,Arial,sans-serif;max-width:560px;margin:0 auto;color:#1e293b">'
    || '<div style="background:#1e3a8a;color:#fff;padding:14px 20px;border-radius:10px 10px 0 0;font-weight:700;font-size:15px">GRUPO EPELSA · Portal de Soporte</div>'
    || '<div style="border:1px solid #e2e8f0;border-top:0;padding:20px;border-radius:0 0 10px 10px;font-size:14px;line-height:1.55">'
    || '<h2 style="margin:0 0 12px;font-size:18px;color:#1e3a8a">' || public._h(titulo) || '</h2>' || cuerpo
    || case when url <> '' then '<p style="margin:20px 0 4px"><a href="' || public._h(url) || '" style="background:#2563eb;color:#fff;text-decoration:none;padding:10px 18px;border-radius:8px;font-weight:600;display:inline-block">'
         || public._h(coalesce(boton,'Abrir el portal')) || '</a></p>' else '' end
    || '<p style="margin:18px 0 0;font-size:11px;color:#94a3b8">Este es un aviso automático del Portal de Soporte. No respondas a este correo.</p>'
    || '</div></div>';
end $$;
revoke all on function public._mail_html(text, text, text) from public, anon, authenticated;

create or replace function public._send_mail(p_to text[], p_subject text, p_html text, p_force boolean default false) returns bigint
language plpgsql security definer set search_path = public as $$
declare c jsonb := public._cfg(); k text := coalesce(c->>'api_key',''); fe text := coalesce(c->>'from_email',''); fn text := coalesce(nullif(c->>'from_name',''),'Soporte Grupo Epelsa');
        dest jsonb; rid bigint;
begin
  if not p_force and coalesce((c->>'activo')::boolean, false) is not true then return null; end if;
  if k = '' or fe = '' or p_to is null or cardinality(p_to) = 0 then return null; end if;
  select coalesce(jsonb_agg(distinct lower(x)), '[]'::jsonb) into dest from unnest(p_to) x where x is not null and x <> '';
  if dest = '[]'::jsonb then return null; end if;
  if c->>'proveedor' = 'resend' then
    select net.http_post(url := 'https://api.resend.com/emails',
      headers := jsonb_build_object('Authorization', 'Bearer ' || k, 'Content-Type', 'application/json'),
      body := jsonb_build_object('from', fn || ' <' || fe || '>', 'to', dest, 'subject', p_subject, 'html', p_html)) into rid;
  else
    select net.http_post(url := 'https://api.brevo.com/v3/smtp/email',
      headers := jsonb_build_object('api-key', k, 'Content-Type', 'application/json', 'accept', 'application/json'),
      body := jsonb_build_object('sender', jsonb_build_object('name', fn, 'email', fe),
              'to', (select jsonb_agg(jsonb_build_object('email', x)) from jsonb_array_elements_text(dest) x),
              'subject', p_subject, 'htmlContent', p_html)) into rid;
  end if;
  return rid;
exception when others then return null;
end $$;
revoke all on function public._send_mail(text[], text, text, boolean) from public, anon, authenticated;

-- ¿Está activado este tipo de aviso? (por defecto, sí)
create or replace function public._ev(p_ev text) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((public._cfg() #>> array['eventos', p_ev])::boolean, true)
         and coalesce((public._cfg()->>'activo')::boolean, false);
$$;
revoke all on function public._ev(text) from public, anon, authenticated;

create or replace function public._staff_mails() returns text[]
language sql stable security definer set search_path = public as $$
  select coalesce(array(select jsonb_array_elements_text(coalesce(public._cfg()->'destinatarios','[]'::jsonb))), '{}');
$$;
revoke all on function public._staff_mails() from public, anon, authenticated;

-- Prueba: envía un correo de ejemplo (aunque los avisos estén desactivados)
create or replace function public.avisos_test(p_to text) returns bigint
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_owner() then raise exception 'Solo el administrador principal'; end if;
  if p_to !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'Correo no válido'; end if;
  return public._send_mail(array[p_to], 'Prueba de avisos · Portal de Soporte',
    public._mail_html('Los avisos por email funcionan ✔', '<p>Si lees esto, la configuración del correo es correcta. A partir de ahora recibirás los avisos del portal en esta dirección.</p>'), true);
end $$;
revoke all on function public.avisos_test(text) from public, anon;
grant execute on function public.avisos_test(text) to authenticated;

-- Estado de los últimos envíos (para diagnosticar: 200/201/202 = enviado, 4xx = error de clave/remitente)
create or replace function public.avisos_ultimos() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_owner() then raise exception 'Solo el administrador principal'; end if;
  return coalesce((select jsonb_agg(x order by x.id desc) from (
      select id, status_code, left(coalesce(content, error_msg, ''), 300) as respuesta, created
      from net._http_response order by id desc limit 10) x), '[]'::jsonb);
exception when others then return '[]'::jsonb;
end $$;
revoke all on function public.avisos_ultimos() from public, anon;
grant execute on function public.avisos_ultimos() to authenticated;

-- 3) DISPARADORES (todos protegidos: si falla el correo, la operación original sigue) ──
-- Nueva incidencia → personal
create or replace function public.av_inc_new() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  begin
    if public._ev('inc_nueva') then
      perform public._send_mail(public._staff_mails(), 'Nueva incidencia #' || new.id || ' · ' || left(new.asunto, 80),
        public._mail_html('Nueva incidencia #' || new.id,
          '<p><b>' || public._h(new.asunto) || '</b></p><p style="color:#475569">' || public._h(coalesce(new.distribuidor, new.user_email)) ||
          ' · Prioridad: <b>' || public._h(new.prioridad) || '</b>' ||
          case when coalesce(new.modelo,'') <> '' then ' · ' || public._h(new.modelo) else '' end || '</p>' ||
          '<p style="background:#f1f5f9;padding:10px 12px;border-radius:8px;white-space:pre-wrap">' || public._h(left(new.descripcion, 600)) || '</p>',
          'Ver la incidencia'));
    end if;
  exception when others then null; end;
  return new;
end $$;
drop trigger if exists av_inc_new_t on public.incidencias;
create trigger av_inc_new_t after insert on public.incidencias for each row execute function public.av_inc_new();

-- Mensaje en una incidencia: de soporte → usuario · del usuario → personal
create or replace function public.av_inc_msg() returns trigger
language plpgsql security definer set search_path = public as $$
declare i record;
begin
  begin
    select id, asunto, user_email into i from public.incidencias where id = new.incidencia_id;
    if new.es_admin then
      if public._ev('inc_respuesta_soporte') then
        perform public._send_mail(array[i.user_email], 'Respuesta a tu incidencia #' || i.id,
          public._mail_html('Soporte ha respondido a tu incidencia #' || i.id,
            '<p style="color:#475569"><b>' || public._h(i.asunto) || '</b></p><p style="background:#f1f5f9;padding:10px 12px;border-radius:8px;white-space:pre-wrap">' ||
            public._h(left(new.texto, 800)) || '</p>', 'Abrir la conversación'));
      end if;
    elsif public._ev('inc_respuesta_usuario') then
      perform public._send_mail(public._staff_mails(), 'Nueva respuesta en la incidencia #' || i.id,
        public._mail_html('Respuesta en la incidencia #' || i.id,
          '<p style="color:#475569"><b>' || public._h(i.asunto) || '</b><br>' || public._h(coalesce(new.autor, '')) || ' ha escrito:</p>' ||
          '<p style="background:#f1f5f9;padding:10px 12px;border-radius:8px;white-space:pre-wrap">' || public._h(left(new.texto, 800)) || '</p>', 'Ver la incidencia'));
    end if;
  exception when others then null; end;
  return new;
end $$;
drop trigger if exists av_inc_msg_t on public.incidencia_msgs;
create trigger av_inc_msg_t after insert on public.incidencia_msgs for each row execute function public.av_inc_msg();

-- Cambio de estado de la incidencia → usuario
create or replace function public.av_inc_estado() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  begin
    if new.estado is distinct from old.estado and auth.uid() is distinct from new.user_id and public._ev('inc_estado') then
      perform public._send_mail(array[new.user_email], 'Tu incidencia #' || new.id || ' ahora está: ' || new.estado,
        public._mail_html('Tu incidencia #' || new.id || ' → ' || new.estado,
          '<p><b>' || public._h(new.asunto) || '</b></p><p>Estado: ' || public._h(old.estado) || ' → <b>' || public._h(new.estado) || '</b></p>', 'Ver la incidencia'));
    end if;
  exception when others then null; end;
  return new;
end $$;
drop trigger if exists av_inc_estado_t on public.incidencias;
create trigger av_inc_estado_t after update on public.incidencias for each row execute function public.av_inc_estado();

-- Solicitudes de RMA: nueva → personal · resuelta → distribuidor
create or replace function public.av_sol() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  begin
    if tg_op = 'INSERT' then
      if public._ev('sol_nueva') then
        perform public._send_mail(public._staff_mails(), 'Nueva solicitud de RMA · ' || coalesce(new.distribuidor, new.user_email),
          public._mail_html('Nueva solicitud de RMA',
            '<p><b>' || public._h(coalesce(new.distribuidor, new.user_email)) || '</b></p><p>Nº de serie: ' || public._h(left(new.num_serie, 200)) ||
            '</p><p>Motivo: ' || public._h(left(new.fallo, 300)) || '</p>', 'Revisar la solicitud'));
      end if;
    elsif new.estado is distinct from old.estado and public._ev('sol_resuelta') then
      perform public._send_mail(array[new.user_email], 'Tu solicitud de RMA ha sido ' || lower(new.estado),
        public._mail_html('Solicitud de RMA ' || lower(new.estado),
          case when new.estado = 'Aprobada'
               then '<p>Hemos aprobado tu solicitud' || case when coalesce(new.rma_id,'') <> '' then ' y se ha creado el RMA <b>' || public._h(new.rma_id) || '</b>' else '' end ||
                    '. Ya puedes ver su estado y descargar la etiqueta en «Mis RMAs».</p>'
               else '<p>Tu solicitud no ha sido aprobada.</p>' || case when coalesce(new.motivo_rechazo,'') <> '' then '<p style="background:#f1f5f9;padding:10px 12px;border-radius:8px">' || public._h(new.motivo_rechazo) || '</p>' else '' end end,
          'Ir a Mis RMAs'));
    end if;
  exception when others then null; end;
  return new;
end $$;
drop trigger if exists av_sol_t on public.rma_solicitudes;
create trigger av_sol_t after insert or update on public.rma_solicitudes for each row execute function public.av_sol();

-- Cuentas: nueva (pendiente) → personal · aprobada → usuario
create or replace function public.av_cuenta() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  begin
    if tg_op = 'INSERT' then
      if new.status = 'pending' and public._ev('cuenta_nueva') then
        perform public._send_mail(public._staff_mails(), 'Cuenta pendiente de aprobar · ' || new.email,
          public._mail_html('Nueva cuenta pendiente de aprobación',
            '<p><b>' || public._h(coalesce(nullif(new.nombre,''), new.email)) || '</b> (' || public._h(new.email) || ')</p><p>Empresa indicada: ' ||
            public._h(coalesce(nullif(new.empresa,''),'—')) || '</p>', 'Ir a Usuarios'));
      end if;
    elsif new.status = 'approved' and old.status is distinct from 'approved' and new.role = 'user' and public._ev('cuenta_aprobada') then
      perform public._send_mail(array[new.email], 'Tu cuenta del Portal de Soporte ya está activa',
        public._mail_html('¡Tu cuenta ha sido aprobada!',
          '<p>Ya puedes entrar al Portal de Soporte con tu correo y contraseña para crear incidencias, solicitar RMAs y consultar el estado de tus equipos.</p>', 'Entrar al portal'));
    end if;
  exception when others then null; end;
  return new;
end $$;
drop trigger if exists av_cuenta_t on public.profiles;
create trigger av_cuenta_t after insert or update on public.profiles for each row execute function public.av_cuenta();

-- Cambio de estado de un RMA → usuarios del distribuidor correspondiente
create or replace function public.av_rma_estado() returns trigger
language plpgsql security definer set search_path = public as $$
declare r record; dest text[]; n int := 0;
begin
  begin
    if new.key <> 'rma_all' or tg_op <> 'UPDATE' or not public._ev('rma_estado') then return new; end if;
    for r in
      select nw.e as ne, od.e as oe
      from (select e->>'id' as id, e from jsonb_array_elements(coalesce(public._unwrap(new.value->'epelsa_rma_data'), '[]'::jsonb)) e) nw
      join (select e->>'id' as id, e from jsonb_array_elements(coalesce(public._unwrap(old.value->'epelsa_rma_data'), '[]'::jsonb)) e) od on od.id = nw.id
      where (nw.e->>'estado') is distinct from (od.e->>'estado')
    loop
      exit when n >= 20; n := n + 1;
      select array_agg(email) into dest from public.profiles
        where status = 'approved' and role = 'user' and public.norm_key(distribuidor) <> '' and public.norm_key(distribuidor) = public.norm_key(r.ne->>'cliente');
      if dest is not null then
        perform public._send_mail(dest, 'Tu RMA ' || (r.ne->>'id') || ' ahora está: ' || (r.ne->>'estado'),
          public._mail_html('Tu RMA ' || (r.ne->>'id') || ' → ' || (r.ne->>'estado'),
            '<p>Estado: ' || public._h(r.oe->>'estado') || ' → <b>' || public._h(r.ne->>'estado') || '</b></p>' ||
            case when coalesce(r.ne->>'modelo','') <> '' then '<p>Equipo: ' || public._h(r.ne->>'modelo') || '</p>' else '' end, 'Ver mis RMAs'));
      end if;
    end loop;
  exception when others then null; end;
  return new;
end $$;
drop trigger if exists av_rma_estado_t on public.epelsa_data;
create trigger av_rma_estado_t after update on public.epelsa_data for each row execute function public.av_rma_estado();

-- 4) RESUMEN PARA EL PANEL DE INICIO (solo personal) ──────────────────
create or replace function public.resumen_portal() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare arr jsonb; ab int := 0; ob int := 0; ce int := 0; viejos int := 0; tot int := 0; e jsonb; f date; chats int := 0;
begin
  if not public.is_staff() then raise exception 'Sin permiso'; end if;
  begin execute 'select public.chat_nuevas()' into chats; exception when others then chats := 0; end;
  arr := public._unwrap((select value from public.epelsa_data where key = 'rma_all') -> 'epelsa_rma_data');
  if arr is not null and jsonb_typeof(arr) = 'array' then
    for e in select * from jsonb_array_elements(arr) loop
      tot := tot + 1;
      case e->>'estado' when 'Abierto' then ab := ab + 1; when 'En observación' then ob := ob + 1; when 'Cerrado' then ce := ce + 1; else null; end case;
      if (e->>'estado') is distinct from 'Cerrado' then
        begin f := (e->>'fecha_apertura')::date; if f < current_date - 30 then viejos := viejos + 1; end if;
        exception when others then null; end;
      end if;
    end loop;
  end if;
  return jsonb_build_object(
    'rmas_total', tot, 'rmas_abiertos', ab, 'rmas_observacion', ob, 'rmas_cerrados', ce, 'rmas_antiguos', viejos,
    'inc_sin_responder', (select count(*) from public.incidencias where estado = 'Pendiente'),
    'inc_en_curso',      (select count(*) from public.incidencias where estado = 'Por confirmar'),
    'chats_sin_atender', chats,
    'inc_total',         (select count(*) from public.incidencias),
    'cuentas_total',     (select count(*) from public.profiles where status = 'approved'),
    'solicitudes',       (select count(*) from public.rma_solicitudes where estado = 'Pendiente'),
    'cuentas',           (select count(*) from public.profiles where status = 'pending'));
end $$;
revoke all on function public.resumen_portal() from public, anon;
grant execute on function public.resumen_portal() to authenticated;


-- ╔═══════════════════════════════════════════════════════════════════╗
-- ║ PARTE 18/21 · supabase_calendario.sql
-- ║ Calendario de empleados (y versión final de resumen_portal)
-- ╚═══════════════════════════════════════════════════════════════════╝
-- ════════════════════════════════════════════════════════════════════
--  CALENDARIO · peticiones de vacaciones / asuntos propios con aprobación
--  Ejecutar en Supabase → SQL Editor (se puede repetir sin riesgo).
--  Requiere haber ejecutado antes supabase_setup.sql, supabase_roles.sql y supabase_avisos.sql
--  Quién puede qué:
--    · Personal (propietario, admin, técnico): crea peticiones y las ve.
--    · Administradores (admin / propietario): aprueban o rechazan.
-- ════════════════════════════════════════════════════════════════════
create table if not exists public.cal_peticiones (
  id           bigint generated always as identity primary key,
  user_id      uuid not null default auth.uid(),
  user_email   text,
  nombre       text,
  tipo         text not null check (tipo in ('vacaciones','asunto','medica')),
  inicio       date not null,
  fin          date not null,
  horas        numeric check (horas is null or (horas > 0 and horas <= 24)),
  notas        text check (char_length(notas) <= 500),
  estado       text not null default 'Pendiente' check (estado in ('Pendiente','Aprobada','Rechazada')),
  motivo       text check (char_length(motivo) <= 300),
  created_at   timestamptz not null default now(),
  resuelta_at  timestamptz,
  resuelta_por text
);
create index if not exists cal_peticiones_estado_idx on public.cal_peticiones(estado, created_at desc);

create or replace function public.cal_pet_before_ins() returns trigger
language plpgsql security definer set search_path = public as $$
declare p record;
begin
  select email, nombre into p from public.profiles where id = auth.uid();
  new.user_id := auth.uid();
  new.user_email := p.email;
  new.nombre := coalesce(nullif(trim(coalesce(new.nombre, '')), ''), nullif(p.nombre, ''), p.email);
  new.estado := 'Pendiente'; new.motivo := null; new.resuelta_at := null; new.resuelta_por := null;
  new.created_at := now();
  if new.fin < new.inicio then raise exception 'La fecha fin no puede ser anterior al inicio'; end if;
  if new.tipo <> 'vacaciones' then new.fin := new.inicio; end if;
  if new.tipo <> 'vacaciones' and new.horas is null then new.horas := 1; end if;
  if new.tipo = 'vacaciones' then new.horas := null; end if;
  return new;
end $$;
drop trigger if exists cal_pet_bi on public.cal_peticiones;
create trigger cal_pet_bi before insert on public.cal_peticiones for each row execute function public.cal_pet_before_ins();

-- Al resolver: solo cambian estado y motivo; se anota quién y cuándo
create or replace function public.cal_pet_before_upd() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if old.estado <> 'Pendiente' then raise exception 'Esta petición ya está resuelta'; end if;
  new.user_id := old.user_id; new.user_email := old.user_email; new.nombre := old.nombre;
  new.tipo := old.tipo; new.inicio := old.inicio; new.fin := old.fin; new.horas := old.horas;
  new.notas := old.notas; new.created_at := old.created_at;
  new.resuelta_at := now();
  new.resuelta_por := (select coalesce(nullif(nombre, ''), email) from public.profiles where id = auth.uid());
  return new;
end $$;
drop trigger if exists cal_pet_bu on public.cal_peticiones;
create trigger cal_pet_bu before update on public.cal_peticiones for each row execute function public.cal_pet_before_upd();

alter table public.cal_peticiones enable row level security;
drop policy if exists calpet_select on public.cal_peticiones;
drop policy if exists calpet_insert on public.cal_peticiones;
drop policy if exists calpet_update on public.cal_peticiones;
drop policy if exists calpet_delete on public.cal_peticiones;
create policy calpet_select on public.cal_peticiones for select to authenticated using (public.is_staff());
create policy calpet_insert on public.cal_peticiones for insert to authenticated with check (public.is_staff());
create policy calpet_update on public.cal_peticiones for update to authenticated using (public.is_admin()) with check (public.is_admin());
create policy calpet_delete on public.cal_peticiones for delete to authenticated
  using (public.is_admin() or (user_id = auth.uid() and estado = 'Pendiente'));
revoke all on public.cal_peticiones from anon;
grant select, insert, update, delete on public.cal_peticiones to authenticated;

-- Avisos por email (requiere supabase_avisos.sql). Se activan/desactivan en «Avisos por email».
--  · Nueva petición → destinatarios configurados (los administradores que aprueban)
--  · Petición resuelta → la persona que la pidió
create or replace function public.av_cal_pet() returns trigger
language plpgsql security definer set search_path = public as $$
declare per text;
begin
  begin
    per := case when new.tipo = 'vacaciones'
                then to_char(new.inicio, 'DD/MM/YYYY') || case when new.fin <> new.inicio then ' → ' || to_char(new.fin, 'DD/MM/YYYY') else '' end
                else to_char(new.inicio, 'DD/MM/YYYY') || ' · ' || coalesce(new.horas, 1) || ' h' end;
    if tg_op = 'INSERT' then
      if public._ev('cal_nueva') then
        perform public._send_mail(public._staff_mails(),
          'Petición de ' || case new.tipo when 'vacaciones' then 'vacaciones' when 'asunto' then 'asuntos propios' else 'cita médica' end || ' · ' || left(new.nombre, 60),
          public._mail_html('Petición pendiente de aprobar',
            '<p><b>' || public._h(new.nombre) || '</b> solicita ' ||
            case new.tipo when 'vacaciones' then 'vacaciones' when 'asunto' then 'asuntos propios' else 'una cita médica' end ||
            ':</p><p style="background:#f1f5f9;padding:10px 12px;border-radius:8px"><b>' || public._h(per) || '</b>' ||
            case when coalesce(new.notas, '') <> '' then '<br>' || public._h(new.notas) else '' end || '</p>' ||
            '<p style="color:#475569">Solo un administrador puede aprobarla (Calendario › Solicitudes, en modo edición).</p>',
            'Abrir el calendario'));
      end if;
    elsif new.estado is distinct from old.estado and new.estado in ('Aprobada', 'Rechazada') and public._ev('cal_resuelta') then
      perform public._send_mail(array[new.user_email],
        'Tu petición de ' || case new.tipo when 'vacaciones' then 'vacaciones' else 'días' end || ' ha sido ' || lower(new.estado),
        public._mail_html('Tu petición ha sido ' || lower(new.estado),
          '<p style="background:#f1f5f9;padding:10px 12px;border-radius:8px"><b>' || public._h(per) || '</b></p>' ||
          case when new.estado = 'Rechazada' and coalesce(new.motivo, '') <> '' then '<p>Motivo: ' || public._h(new.motivo) || '</p>' else '' end ||
          '<p style="color:#475569">Resuelta por ' || public._h(coalesce(new.resuelta_por, 'un administrador')) || '.</p>',
          'Abrir el calendario'));
    end if;
  exception when others then null; end;
  return new;
end $$;
drop trigger if exists av_cal_pet_t on public.cal_peticiones;
create trigger av_cal_pet_t after insert or update on public.cal_peticiones for each row execute function public.av_cal_pet();

-- Resumen del panel de inicio (añade las peticiones del calendario)
create or replace function public.resumen_portal() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare arr jsonb; ab int := 0; ob int := 0; ce int := 0; viejos int := 0; tot int := 0; e jsonb; f date; chats int := 0;
begin
  if not public.is_staff() then raise exception 'Sin permiso'; end if;
  begin execute 'select public.chat_nuevas()' into chats; exception when others then chats := 0; end;
  arr := public._unwrap((select value from public.epelsa_data where key = 'rma_all') -> 'epelsa_rma_data');
  if arr is not null and jsonb_typeof(arr) = 'array' then
    for e in select * from jsonb_array_elements(arr) loop
      tot := tot + 1;
      case e->>'estado' when 'Abierto' then ab := ab + 1; when 'En observación' then ob := ob + 1; when 'Cerrado' then ce := ce + 1; else null; end case;
      if (e->>'estado') is distinct from 'Cerrado' then
        begin f := (e->>'fecha_apertura')::date; if f < current_date - 30 then viejos := viejos + 1; end if;
        exception when others then null; end;
      end if;
    end loop;
  end if;
  return jsonb_build_object(
    'rmas_total', tot, 'rmas_abiertos', ab, 'rmas_observacion', ob, 'rmas_cerrados', ce, 'rmas_antiguos', viejos,
    'inc_sin_responder', (select count(*) from public.incidencias where estado = 'Pendiente'),
    'inc_en_curso',      (select count(*) from public.incidencias where estado = 'Por confirmar'),
    'chats_sin_atender', chats,
    'inc_total',         (select count(*) from public.incidencias),
    'cuentas_total',     (select count(*) from public.profiles where status = 'approved'),
    'solicitudes',       (select count(*) from public.rma_solicitudes where estado = 'Pendiente'),
    'cuentas',           (select count(*) from public.profiles where status = 'pending'),
    'cal_pendientes',    (select count(*) from public.cal_peticiones where estado = 'Pendiente'),
    'cal_vacaciones',    (select count(*) from public.cal_peticiones where estado = 'Pendiente' and tipo = 'vacaciones'));
end $$;
revoke all on function public.resumen_portal() from public, anon;
grant execute on function public.resumen_portal() to authenticated;


-- ╔═══════════════════════════════════════════════════════════════════╗
-- ║ PARTE 19/21 · supabase_repositorio.sql
-- ║ Documentación / repositorio de archivos
-- ╚═══════════════════════════════════════════════════════════════════╝
-- ════════════════════════════════════════════════════════════════════
--  PORTAL DE SOPORTE · REPOSITORIO: DOCUMENTACIÓN y ACTUALIZACIONES
--  Ejecutar en Supabase > SQL Editor (se puede repetir sin problema).
--  Requiere supabase_roles.sql.
--  · Ver y descargar: cualquier cuenta aprobada (los marcados «solo personal» únicamente el personal)
--  · Subir y editar fichas: administradores y principal
--  · Eliminar: SOLO el administrador principal
--  La tabla guarda los datos del fichero y su «path»; el fichero vive en el bucket privado «repositorio».
--  Para cambiar de alojamiento solo hay que copiar el bucket y mantener los mismos paths.
-- ════════════════════════════════════════════════════════════════════

create table if not exists public.repo_items (
  id           bigint generated always as identity primary key,
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now(),
  seccion      text not null check (seccion in ('documentacion','actualizaciones')),
  titulo       text not null check (char_length(titulo) between 3 and 200),
  descripcion  text check (char_length(descripcion) <= 2000),
  categoria    text check (char_length(categoria) <= 60),     -- Manual, Guía, Ficha… / Firmware, Software, Driver…
  modelo       text check (char_length(modelo) <= 120),
  version      text check (char_length(version) <= 60),
  idioma       text check (char_length(idioma) <= 30),
  fecha        date not null default current_date,            -- fecha del documento / de la versión
  nombre       text not null check (char_length(nombre) between 1 and 200),
  mime         text check (char_length(mime) <= 150),
  size         bigint not null check (size > 0),
  path         text not null unique check (char_length(path) <= 400),
  solo_personal boolean not null default false,
  user_id      uuid references auth.users(id) on delete set null default auth.uid(),
  user_email   text
);
create index if not exists repo_items_sec_idx on public.repo_items(seccion, fecha desc);

create or replace function public.repo_before_write() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    new.user_id := auth.uid();
    new.user_email := (select email from public.profiles where id = auth.uid());
    if split_part(new.path, '/', 1) <> new.seccion then raise exception 'Ruta de archivo no válida'; end if;
  else  -- al editar no se puede cambiar el fichero ni la sección
    new.seccion := old.seccion; new.path := old.path; new.nombre := old.nombre;
    new.mime := old.mime; new.size := old.size; new.user_id := old.user_id;
    new.user_email := old.user_email; new.created_at := old.created_at;
  end if;
  new.updated_at := now();
  return new;
end $$;
drop trigger if exists repo_bw on public.repo_items;
create trigger repo_bw before insert or update on public.repo_items
  for each row execute function public.repo_before_write();

alter table public.repo_items enable row level security;
drop policy if exists repo_select on public.repo_items;
drop policy if exists repo_insert on public.repo_items;
drop policy if exists repo_update on public.repo_items;
drop policy if exists repo_delete on public.repo_items;
create policy repo_select on public.repo_items for select to authenticated
  using (public.is_approved() and (not solo_personal or public.is_staff()));
create policy repo_insert on public.repo_items for insert to authenticated with check (public.is_admin());
create policy repo_update on public.repo_items for update to authenticated using (public.is_admin()) with check (public.is_admin());
create policy repo_delete on public.repo_items for delete to authenticated using (public.is_owner());
grant select, insert, update, delete on public.repo_items to authenticated;

-- ALMACÉN DE ARCHIVOS (Storage): bucket privado «repositorio» ──────────
insert into storage.buckets (id, name, public)
values ('repositorio', 'repositorio', false)
on conflict (id) do update set public = false;
-- (El tamaño máximo por archivo lo marca el plan de Supabase: 50 MB en Free. Ajustable en Storage › Settings.)

create or replace function public.repo_file_ok(p_name text) returns boolean
language sql stable security definer set search_path = public as
$$ select public.is_approved() and exists(select 1 from public.repo_items i
        where i.path = p_name and (not i.solo_personal or public.is_staff())) $$;
revoke all on function public.repo_file_ok(text) from public, anon;
grant execute on function public.repo_file_ok(text) to authenticated;

drop policy if exists repo_files_select on storage.objects;
drop policy if exists repo_files_insert on storage.objects;
drop policy if exists repo_files_delete on storage.objects;
create policy repo_files_select on storage.objects for select to authenticated
  using (bucket_id = 'repositorio' and (public.repo_file_ok(name) or public.is_admin()));
create policy repo_files_insert on storage.objects for insert to authenticated
  with check (bucket_id = 'repositorio' and public.is_admin() and split_part(name, '/', 1) in ('documentacion','actualizaciones'));
create policy repo_files_delete on storage.objects for delete to authenticated
  using (bucket_id = 'repositorio' and public.is_owner());


-- ╔═══════════════════════════════════════════════════════════════════╗
-- ║ PARTE 20/21 · supabase_formaciones.sql
-- ║ Formaciones (vídeos de YouTube) y Soluciones rápidas (publicaciones)
-- ╚═══════════════════════════════════════════════════════════════════╝
-- ════════════════════════════════════════════════════════════════════
--  PORTAL DE SOPORTE · FORMACIONES (vídeos de YouTube) y SOLUCIONES RÁPIDAS
--  Ejecutar en Supabase > SQL Editor (se puede repetir sin problema).
--  Requiere supabase_roles.sql.
--  · Ver: cualquier cuenta aprobada (todos los roles)
--  · Añadir y editar: administradores y principal
--  · Eliminar: SOLO el administrador principal
--  Los vídeos no se guardan aquí: solo el identificador de YouTube, el título y la sección.
--  Los apartados y productos son editables (formaciones_cat): los administradores crean y renombran,
--  solo el principal elimina (y solo si están vacíos).
--  Cada apartado/producto puede llevar una foto (bucket privado «formaciones»).
--  Las publicaciones de Soluciones rápidas admiten hasta 4 imágenes (bucket privado «soluciones»).
-- ════════════════════════════════════════════════════════════════════

-- ── FORMACIONES ─────────────────────────────────────────────────────
create table if not exists public.formaciones (
  id          bigint generated always as identity primary key,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  seccion     text not null,                       -- clave de formaciones_cat (producto, o apartado sin productos)
  video_id    text not null check (video_id ~ '^[A-Za-z0-9_-]{11}$'),
  inicio      integer not null default 0 check (inicio between 0 and 86400),   -- segundo de inicio (?t= del enlace)
  titulo      text not null check (char_length(titulo) between 3 and 200),
  user_id     uuid references auth.users(id) on delete set null default auth.uid(),
  user_nombre text,
  unique (seccion, video_id)
);
create index if not exists formaciones_sec_idx on public.formaciones(seccion, created_at desc);

create or replace function public.formaciones_before_write() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    new.user_id := auth.uid();
    new.user_nombre := coalesce((select nullif(nombre,'') from public.profiles where id = auth.uid()),
                                (select email from public.profiles where id = auth.uid()));
  else  -- al editar solo se puede cambiar el título
    new.seccion := old.seccion; new.video_id := old.video_id; new.inicio := old.inicio;
    new.user_id := old.user_id; new.user_nombre := old.user_nombre; new.created_at := old.created_at;
  end if;
  new.updated_at := now();
  return new;
end $$;
drop trigger if exists formaciones_bw on public.formaciones;
create trigger formaciones_bw before insert or update on public.formaciones
  for each row execute function public.formaciones_before_write();

alter table public.formaciones enable row level security;
drop policy if exists formaciones_select on public.formaciones;
drop policy if exists formaciones_insert on public.formaciones;
drop policy if exists formaciones_update on public.formaciones;
drop policy if exists formaciones_delete on public.formaciones;
create policy formaciones_select on public.formaciones for select to authenticated using (public.is_approved());
create policy formaciones_insert on public.formaciones for insert to authenticated with check (public.is_admin());
create policy formaciones_update on public.formaciones for update to authenticated using (public.is_admin()) with check (public.is_admin());
create policy formaciones_delete on public.formaciones for delete to authenticated using (public.is_owner());
grant select, insert, update, delete on public.formaciones to authenticated;

-- ── APARTADOS Y PRODUCTOS DE FORMACIONES ────────────────────────────
create table if not exists public.formaciones_cat (
  id         bigint generated always as identity primary key,
  created_at timestamptz not null default now(),
  clave      text not null unique check (clave ~ '^[a-z0-9_]{1,40}$'),
  nombre     text not null check (char_length(nombre) between 2 and 60),
  padre      text references public.formaciones_cat(clave) on delete restrict,   -- null = apartado; con valor = producto
  orden      integer not null default 0,
  imagen     text                                   -- foto de la tarjeta (archivo del bucket «formaciones»)
);
alter table public.formaciones_cat add column if not exists imagen text;
alter table public.formaciones_cat add column if not exists oculto boolean not null default false;   -- true = solo lo ven los administradores
alter table public.formaciones_cat drop constraint if exists formaciones_cat_imagen_ok;
alter table public.formaciones_cat add constraint formaciones_cat_imagen_ok check (imagen is null or imagen ~ '^[A-Za-z0-9_-]{8,64}\.(jpg|png|webp)$');
insert into public.formaciones_cat (clave, nombre, padre, orden) values
  ('evo','Gama EVO',null,1), ('internas','Formaciones internas',null,2)
on conflict (clave) do nothing;
insert into public.formaciones_cat (clave, nombre, padre, orden) values
  ('marte','Marte','evo',1), ('touchscale','Touchscale','evo',2), ('touchscale_xs','Touchscale XS','evo',3)
on conflict (clave) do nothing;

create or replace function public.formaciones_cat_guard() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'UPDATE' then      -- solo se puede cambiar el nombre y el orden
    new.clave := old.clave; new.padre := old.padre; new.created_at := old.created_at;
    return new;
  end if;
  if tg_op = 'INSERT' then
    if new.padre is not null and exists (select 1 from public.formaciones_cat c where c.clave = new.padre and c.padre is not null) then
      raise exception 'Un producto no puede colgar de otro producto';
    end if;
    return new;
  end if;
  -- DELETE: solo si está vacío
  if exists (select 1 from public.formaciones where seccion = old.clave) then
    raise exception 'No se puede eliminar: contiene vídeos';
  end if;
  return old;
end $$;
drop trigger if exists formaciones_cat_g on public.formaciones_cat;
create trigger formaciones_cat_g before insert or update or delete on public.formaciones_cat
  for each row execute function public.formaciones_cat_guard();

alter table public.formaciones_cat enable row level security;
drop policy if exists fcat_select on public.formaciones_cat;
drop policy if exists fcat_insert on public.formaciones_cat;
drop policy if exists fcat_update on public.formaciones_cat;
drop policy if exists fcat_delete on public.formaciones_cat;
create policy fcat_select on public.formaciones_cat for select to authenticated using (public.is_approved());
create policy fcat_insert on public.formaciones_cat for insert to authenticated with check (public.is_admin());
create policy fcat_update on public.formaciones_cat for update to authenticated using (public.is_admin()) with check (public.is_admin());
create policy fcat_delete on public.formaciones_cat for delete to authenticated using (public.is_owner());
grant select, insert, update, delete on public.formaciones_cat to authenticated;

-- ── VISIBILIDAD: un apartado/producto oculto (o con el apartado padre oculto) solo lo ven los administradores ──
create or replace function public.fcat_visible(k text) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select not c.oculto and (c.padre is null or not coalesce((select p.oculto from public.formaciones_cat p where p.clave = c.padre), false))
                   from public.formaciones_cat c where c.clave = k), false);
$$;
grant execute on function public.fcat_visible(text) to authenticated;
drop policy if exists fcat_select on public.formaciones_cat;
create policy fcat_select on public.formaciones_cat for select to authenticated
  using (public.is_admin() or (public.is_approved() and public.fcat_visible(clave)));
drop policy if exists formaciones_select on public.formaciones;
create policy formaciones_select on public.formaciones for select to authenticated
  using (public.is_admin() or (public.is_approved() and public.fcat_visible(seccion)));

-- la sección de cada vídeo pasa a ser una clave de formaciones_cat (antes era una lista fija)
alter table public.formaciones drop constraint if exists formaciones_seccion_check;
alter table public.formaciones drop constraint if exists formaciones_seccion_fk;
alter table public.formaciones add constraint formaciones_seccion_fk
  foreign key (seccion) references public.formaciones_cat(clave) on update restrict on delete restrict;

-- ── SOLUCIONES RÁPIDAS (publicaciones) ──────────────────────────────
create table if not exists public.soluciones (
  id          bigint generated always as identity primary key,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  tipo        text not null default 'Solución' check (tipo in ('Truco','Consejo','Solución')),
  titulo      text not null check (char_length(titulo) between 3 and 200),
  contenido   text not null check (char_length(contenido) between 1 and 20000),
  etiquetas   text[] not null default '{}' check (cardinality(etiquetas) <= 12),
  imagenes    text[] not null default '{}',   -- nombres de archivo en el bucket «soluciones»
  user_id     uuid references auth.users(id) on delete set null default auth.uid(),
  user_nombre text
);
alter table public.soluciones add column if not exists imagenes text[] not null default '{}';
alter table public.soluciones drop constraint if exists soluciones_imagenes_max;
alter table public.soluciones add constraint soluciones_imagenes_max check (cardinality(imagenes) <= 4);
create index if not exists soluciones_fecha_idx on public.soluciones(created_at desc);

create or replace function public.soluciones_before_write() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    new.user_id := auth.uid();
    new.user_nombre := coalesce((select nullif(nombre,'') from public.profiles where id = auth.uid()),
                                (select email from public.profiles where id = auth.uid()));
  else
    new.user_id := old.user_id; new.user_nombre := old.user_nombre; new.created_at := old.created_at;
  end if;
  if exists (select 1 from unnest(new.imagenes) p where p !~ '^[A-Za-z0-9_-]{8,64}\.(jpg|png|webp)$') then
    raise exception 'Nombre de imagen no válido';
  end if;
  new.updated_at := now();
  return new;
end $$;
drop trigger if exists soluciones_bw on public.soluciones;
create trigger soluciones_bw before insert or update on public.soluciones
  for each row execute function public.soluciones_before_write();

alter table public.soluciones enable row level security;
drop policy if exists soluciones_select on public.soluciones;
drop policy if exists soluciones_insert on public.soluciones;
drop policy if exists soluciones_update on public.soluciones;
drop policy if exists soluciones_delete on public.soluciones;
create policy soluciones_select on public.soluciones for select to authenticated using (public.is_approved());
create policy soluciones_insert on public.soluciones for insert to authenticated with check (public.is_admin());
create policy soluciones_update on public.soluciones for update to authenticated using (public.is_admin()) with check (public.is_admin());
create policy soluciones_delete on public.soluciones for delete to authenticated using (public.is_owner());
grant select, insert, update, delete on public.soluciones to authenticated;

-- ── IMÁGENES de las publicaciones (Storage, bucket privado) ─────────
insert into storage.buckets (id, name, public, file_size_limit)
values ('soluciones', 'soluciones', false, 3145728)
on conflict (id) do update set public = false, file_size_limit = 3145728;

drop policy if exists sol_img_select on storage.objects;
drop policy if exists sol_img_insert on storage.objects;
drop policy if exists sol_img_delete on storage.objects;
create policy sol_img_select on storage.objects for select to authenticated
  using (bucket_id = 'soluciones' and public.is_approved());
create policy sol_img_insert on storage.objects for insert to authenticated
  with check (bucket_id = 'soluciones' and public.is_admin() and name ~ '^[A-Za-z0-9_-]{8,64}\.(jpg|png|webp)$');
create policy sol_img_delete on storage.objects for delete to authenticated
  using (bucket_id = 'soluciones' and public.is_admin());

-- ── FOTOS de apartados y productos de Formaciones (bucket privado) ──
insert into storage.buckets (id, name, public, file_size_limit)
values ('formaciones', 'formaciones', false, 3145728)
on conflict (id) do update set public = false, file_size_limit = 3145728;

drop policy if exists form_img_select on storage.objects;
drop policy if exists form_img_insert on storage.objects;
drop policy if exists form_img_delete on storage.objects;
create policy form_img_select on storage.objects for select to authenticated
  using (bucket_id = 'formaciones' and public.is_approved());
create policy form_img_insert on storage.objects for insert to authenticated
  with check (bucket_id = 'formaciones' and public.is_admin() and name ~ '^[A-Za-z0-9_-]{8,64}\.(jpg|png|webp)$');
create policy form_img_delete on storage.objects for delete to authenticated
  using (bucket_id = 'formaciones' and public.is_admin());


-- ╔═══════════════════════════════════════════════════════════════════╗
-- ║ PARTE 21/21 · supabase_rmas2.sql
-- ║ Parche: estado «En revisión» en el contador del panel
-- ╚═══════════════════════════════════════════════════════════════════╝
-- ════════════════════════════════════════════════════════════════════
--  PORTAL DE SOPORTE · RMAs v2 · Estado «En observación» pasa a llamarse «En revisión»
--  Ejecutar en Supabase > SQL Editor (se puede repetir sin problema).
--  Actualiza el contador del panel de inicio para que cuente ambos nombres.
-- ════════════════════════════════════════════════════════════════════
do $$
declare d text;
begin
  select pg_get_functiondef('public.resumen_portal()'::regprocedure) into d;
  if d like '%''En revisión''%' then return; end if;
  d := replace(d, 'when ''En observación'' then', 'when ''En observación'' then ob := ob + 1; when ''En revisión'' then');
  execute d;
end $$;
