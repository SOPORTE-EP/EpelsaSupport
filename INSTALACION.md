# Puesta en marcha en un proyecto nuevo (GitHub + Supabase)

Tiempo aproximado: 20–30 minutos. Orden recomendado: **1 → 2 → 3 → 4 → 5 → 6**.

## 1. Supabase: crear el proyecto
1. En <https://supabase.com/dashboard> → **New project** (elige región UE, p. ej. *Frankfurt*, y guarda la contraseña de la base de datos).
2. Cuando termine, ve a **Project Settings → API** (o *API Keys*) y copia:
   - **Project URL** → `https://xxxxxxxx.supabase.co`
   - **Publishable key** → `sb_publishable_…` (si solo ves *anon key*, también sirve).
   - ⛔ No uses ni copies la `sb_secret_` / `service_role`.

## 2. Supabase: crear las tablas y la seguridad
1. **SQL Editor → New query**, pega **todo** el contenido de `database/supabase_UNIFICADO.sql` y pulsa **Run**.
2. Es repetible: si algo falla o lo actualizas más adelante, vuelve a ejecutarlo sin miedo (no borra datos).
3. Crea solos los 5 buckets de archivos (`incidencias`, `chat`, `repositorio`, `soluciones`, `formaciones`) y las políticas de acceso.
4. Si diera error por `pg_net`: **Database → Extensions →** busca `pg_net` → actívala y vuelve a ejecutar el script.

## 3. GitHub: crear el repositorio y subir el portal
1. <https://github.com/new> → nombre p. ej. `Support` → **Public** (GitHub Pages gratis lo requiere en cuentas gratuitas) → *Create repository*.
2. **Add file → Upload files** y arrastra **todo el contenido** de esta carpeta (incluida `database/`, `.nojekyll` y `.gitignore`; si no ves los archivos que empiezan por punto, súbelos desde la terminal o créalos con *Add file → Create new file*). *Commit changes*.
3. **Antes o después de subir, configura la conexión** (paso 4).

## 4. Poner TU conexión en `portal-core.js`
1. En GitHub abre `portal-core.js` → icono ✏️ (Edit).
2. Cerca del principio sustituye:
   ```js
   url: 'PEGA_AQUI_LA_URL_DE_TU_PROYECTO',
   key: 'PEGA_AQUI_LA_CLAVE_PUBLISHABLE'
   ```
   por tu URL y tu clave publishable (entre comillas simples). *Commit changes*.

## 5. GitHub Pages: publicar la web
1. Repositorio → **Settings → Pages** → *Source*: **Deploy from a branch** → rama `main`, carpeta `/ (root)` → **Save**.
2. En 1–2 minutos la web estará en `https://TU_USUARIO.github.io/NOMBRE_REPO/`.

## 6. Supabase: autenticación y primer administrador
1. **Authentication → URL Configuration**:
   - *Site URL*: `https://TU_USUARIO.github.io/NOMBRE_REPO/`
   - *Redirect URLs*: añade esa misma dirección (y `…/index.html`).
2. **Authentication → Sign In / Providers → Email**: deja activado *Confirm email* si quieres verificación por correo.
   - El envío de correos integrado de Supabase tiene un límite muy bajo (pocos correos por hora). Para uso real configura un SMTP propio en **Authentication → Emails → SMTP Settings** (Resend, Brevo, etc.).
3. Abre la web y **regístrate con tu correo** (confírmalo si te lo pide).
4. **SQL Editor** → ejecuta con TU correo para ser Administrador principal:
   ```sql
   update public.profiles set role='owner', status='approved' where email='tu_correo@ejemplo.com';
   ```
5. Recarga con Ctrl+F5: verás el ★ junto a tu nombre y todas las tarjetas. El resto de cuentas las apruebas desde **Usuarios**.

## Comprobación rápida
- Abajo a la derecha debe poner **Versión: 13.9**.
- Si ves el cartel amarillo «Falta configurar la conexión», revisa el paso 4.
- Si el login da error de red: URL/clave mal copiadas, o falta la *Site URL* del paso 6.
- Página de diagnóstico: `diagnostico.html`.

## Traer los datos del proyecto de pruebas (opcional)
Ver `database/LEEME_base_de_datos.md`, sección 3 (tablas, cuentas y buckets). Las contraseñas están cifradas y no se pueden mostrar: lo habitual es que los usuarios se registren de nuevo o usen «Restablecer contraseña».

## Cambiar de hosting más adelante
Es una web estática: basta copiar la carpeta a cualquier hosting con HTTPS y actualizar la *Site URL* y las *Redirect URLs* de Supabase. Los datos permanecen en Supabase.
