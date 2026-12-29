# Portal de Soporte · Grupo Epelsa — Guía de la base de datos

Versión del portal: 2.13.4 · Fecha: 28/12/2026

## 1. Instalación desde cero (Supabase)
1. Crea el proyecto en Supabase.
2. En `portal-core.js` pon la **URL del proyecto** y la **clave publicable** (`sb_publishable_…`). Nunca pongas la `sb_secret_` / service_role en ninguna página.
3. Abre **SQL Editor** y ejecuta **`supabase_UNIFICADO.sql`** de una sola vez. Es repetible: puedes volver a ejecutarlo tras cada actualización sin perder datos.
4. Registra tu cuenta en la web y, en el **SQL Editor**, ejecuta (con tu correo):
   `update public.profiles set role = 'owner', status = 'approved' where email = 'tu_correo@ejemplo.com';`
   El rango de administrador principal solo se puede conceder desde SQL, nunca desde la web.
5. (Opcional) Avisos por email: en la página de Avisos configura tu proveedor (Resend o Brevo). Requiere la extensión `pg_net`, que Supabase ya incluye.

## 2. Orden de los scripts (ya aplicado en el unificado)
| # | Archivo | Contenido |
|---|---|---|
| 1 | supabase_setup | Perfiles, datos legacy (`epelsa_data`), actividad, almacenamiento base |
| 2 | supabase_solicitudes | Solicitudes de RMA de distribuidores |
| 3 | supabase_roles | Roles owner/admin/tech/user y funciones `is_admin`, `is_owner`, `is_staff`, `is_approved` |
| 4–8 | usuarios, empleado, departamentos, actividad_admin, eliminar_usuarios | Gestión de cuentas |
| 9–11 | incidencias, incidencias2, incidencias3 | Incidencias (estados, asignación, historial) |
| 12–16 | chat, chat2, chat3, chat4, chat5 | Chat (conversaciones, presencia, no molestar, no leídos) |
| 17 | avisos | Avisos del inicio, emails (`pg_net`) y `resumen_portal()` |
| 18 | calendario | Calendario y versión final de `resumen_portal()` |
| 19 | repositorio | Documentación |
| 20 | formaciones | Formaciones (vídeos de YouTube) y Soluciones rápidas (publicaciones) |
| 21 | rmas2 | Parche «En revisión» en el contador del panel |

Si alguna vez ejecutas los archivos sueltos, respeta este orden. `calendario` debe ir después de `avisos`, y `rmas2` siempre el último.

## 3. Copia de seguridad / traslado de datos
Tablas del esquema `public`: actividad, cal_peticiones, chat_conv, chat_hilos, chat_mensajes, chat_msgs, chat_presencia, epelsa_data, incidencia_adjuntos, incidencia_hist, incidencia_msgs, incidencia_vistas, incidencias, portal_config, profiles, formaciones, formaciones_cat, repo_items, rma_solicitudes, soporte_presencia.

Además hay que llevar:
- **Cuentas** (`auth.users`): contienen las contraseñas ya cifradas con bcrypt, que no se pueden leer ni mostrar.
- **Archivos** de los 5 buckets de Storage: `incidencias`, `chat`, `repositorio`, `soluciones` (imágenes de Soluciones rápidas), `formaciones` (fotos de las tarjetas de Formaciones).

Los RMAs, claves y calendario viven en `epelsa_data` (y una copia en el navegador), así que se trasladan con esa tabla.

## 4. Si cambias a otra base de datos
- **Otro proyecto Supabase, o Supabase autoalojado:** es lo más sencillo. Ejecuta el unificado, importa los datos (`pg_dump --data-only` de `public` y `auth.users`), copia los buckets y cambia la URL/clave en `portal-core.js`. Las cuentas siguen funcionando.
- **PostgreSQL normal:** los scripts dependen de piezas propias de Supabase, que habría que reemplazar:
  - `auth.uid()`, la tabla `auth.users` y los roles `anon` / `authenticated` (identidad y seguridad por filas, RLS).
  - `storage.buckets` / `storage.objects` (archivos adjuntos).
  - **PostgREST** (la API REST y `/rpc/…` que usan las páginas) y el servicio de inicio de sesión (GoTrue).
  - `pg_net` (solo para el envío de emails).
  Es viable (PostgREST + un servicio de login + un almacenamiento tipo S3/MinIO), pero es un proyecto aparte. Las páginas solo hablan con una URL de API y una clave, así que el cambio se concentra en `portal-core.js`.
- **Hosting de las páginas (GitHub Pages → otro):** son archivos estáticos. Copia la carpeta tal cual y comprueba que el nuevo dominio esté permitido en Supabase (Authentication > URL Configuration).

## 5. Pendiente de endurecer
El «los administradores no pueden borrar» se aplica en la interfaz. A nivel de base de datos (RLS) todavía puede borrar un administrador que llame a la API directamente. Si quieres, se bloquea también en SQL.
