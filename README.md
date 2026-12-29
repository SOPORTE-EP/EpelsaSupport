# Portal de Soporte · Grupo Epelsa

Portal web estático (HTML + JavaScript, sin compilación) con Supabase como base de datos, autenticación y almacenamiento.

- **Módulos:** Incidencias, RMAs, Hojas de claves, Calendario, Documentación, Formaciones, Soluciones rápidas, Actualizaciones, Chat de ayuda, Usuarios y Registro de actividad.
- **Roles:** Administrador principal · Administrador · Empleado · Distribuidor.
- **Instalación:** ver [`INSTALACION.md`](INSTALACION.md).
- **Base de datos:** [`database/supabase_UNIFICADO.sql`](database/supabase_UNIFICADO.sql) (repetible) y su guía [`database/LEEME_base_de_datos.md`](database/LEEME_base_de_datos.md).

> Seguridad: en `portal-core.js` solo va la URL del proyecto y la clave **publishable** (pública por diseño; la protección real son las políticas RLS de la base de datos). **Nunca** subas la clave `sb_secret_` / `service_role`.
