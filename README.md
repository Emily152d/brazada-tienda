# Emily Natación · Tienda y clases de natación

Sitio de Emily Duncan (marca Emily Natación): tienda en línea para vender equipo de natación en Costa Rica: gafas, gorras, tablas, manoplas, aletas, trajes de baño y accesorios.

- El cliente arma su carrito, elige talla y color, y escoge la entrega (en clase, mensajería GAM o Correos de Costa Rica).
- El pedido se confirma por WhatsApp y se paga con SINPE Móvil.
- Es un sitio estático (`index.html`, `clases.html`, `contacto.html`, `solicitudes.html`, `comprobante-pedido.html`, `entrenadora.html` y `privacidad.html`) publicado con GitHub Pages. Los datos, las cuentas y los archivos viven en Supabase (Postgres, Auth y Storage) y las funciones de servidor en `supabase/functions/`.

## Configuración

Al inicio del `<script>` en `index.html` está el bloque `CONFIG`:

- `whatsapp`: número de la profe con código de país (por ejemplo `5068XXXXXXX`).
- `sinpe`: número y nombre para el pago por SINPE Móvil.
- `entregas`: formas de entrega y sus costos.

Los productos se cargan de la tabla `products` de Supabase (ver Mantenimiento); `PRODUCTS` en `index.html` empieza vacío.

> Prototipo para revisión: los productos, precios y números son de ejemplo.

## Clases y reservas (`clases.html`)

- El catálogo y la inscripción usan los paquetes activos de Supabase. Emily confirma el paquete en Panel → Alumnos para habilitar la mensualidad, que vence el día 5.
- Cuentas de alumnos: reservar, cambiar fecha o cancelar hasta 12 horas antes, y ver el próximo pago y el historial.
- Panel de la profe: agenda del día, grupos de 1 a 3 personas, alumnos y confirmación de pagos.
- Datos en Supabase. El esquema, las reglas de seguridad (RLS) y las funciones están en `supabase/schema.sql`; se ejecuta en Supabase > SQL Editor.
- El panel está disponible para `profe` y `soporte` con los mismos permisos operativos. Los nuevos registros reciben el rol `alumno`, para adultos y responsables.
- Una persona con acceso al SQL Editor puede asignar el rol a una cuenta registrada con `update public.profiles set role = 'profe' where email = '...';`. Para soporte, usá `'soporte'`.

## Marca

Identidad según el brandbook de Emily Natación (`PRODUCT.md`): logos en `assets/` (`logo-emily` para fondos claros, `logo-emily-blanco` para oscuros, `emily-kids` para lo de niños), paleta celeste y morada, Poppins + Playfair Display. Instagram: [@emily.natacion](https://www.instagram.com/emily.natacion).

## Mantenimiento

- **Supabase activo:** `.github/workflows/mantener-supabase.yml` consulta la base todos los días (14:17 UTC) para que el plan gratuito no la pause. Ojo: GitHub desactiva las tareas programadas si el repositorio pasa 60 días sin cambios; si llega un correo de GitHub avisando, se reactiva en la pestaña Actions.
- **Respaldo semanal:** `scripts/respaldo.sh` guarda en `~/Respaldos/emily-natacion/AAAA-MM-DD-HHMMSS/` las 18 tablas de negocio y operación (incluidas las vinculaciones de pedidos y las cuotas públicas), las cuentas de Auth (`auth_users.json`, `auth_identities.json`, con hash de contraseña), los buckets y los archivos de Storage (`storage/<bucket>/...` con su SHA-256) y un `conteos.json`. Conserva los 12 más recientes. La tarea de macOS corre los domingos a las 9:00 y registra el resultado en `respaldo.log`. Usa la sesión de la CLI de Supabase y, para bajar los archivos, la clave de servicio (secret key) del proyecto, que se guarda una sola vez en el llavero de macOS: `security add-generic-password -a "$USER" -s emily-natacion-service-key -w` (pide la clave sin mostrarla). La carpeta del respaldo contiene datos personales y hashes: no la subas a la nube sin cifrar ni la compartas.
- **Restauración (probada en un Supabase local con datos sintéticos):**
  1. Creá un proyecto Supabase vacío y ejecutá `supabase/schema.sql` en el SQL Editor. Los respaldos completos anteriores a las tablas de vinculaciones y cuotas también se pueden restaurar. Las cuentas históricas conservan los datos de privacidad que constan en el respaldo.
  2. `EMILY_RESTORE_DB_URL=<cadena de conexión percent-encoded> EMILY_RESTORE_API_URL=<https://REF.supabase.co> EMILY_RESTORE_SERVICE_KEY=<secret key> scripts/restaurar.sh ~/Respaldos/emily-natacion/<carpeta>`.
  3. El script carga cuentas y tablas en una sola transacción, sube los archivos y vuelve a respaldar el destino para compararlo: debe terminar con `Verificado: cuentas, filas, referencias y archivos coinciden`. Si el destino ya tiene datos o es el proyecto de producción, se niega salvo `EMILY_RESTORE_FORCE=1`.
  4. Después: actualizá la URL y la clave publicable del proyecto en la web y el origen de Supabase en `scripts/csp.py`, ejecutá `python3 scripts/csp.py` para regenerar la política de contenido y sus hashes, volvé a desplegar las funciones (`supabase functions deploy`) y los secretos (`RESEND_API_KEY`, etc.), y recreá las tareas de Cron. Las sesiones abiertas se cierran: cada persona vuelve a ingresar con su contraseña.
  Para ensayar sin riesgo, usá `EMILY_BACKUP_DB_URL`/`EMILY_BACKUP_API_URL`/`EMILY_BACKUP_SERVICE_KEY` con `respaldo.sh` contra un `supabase start` local.
- **Privacidad:** `privacidad.html` (Ley 8968, cambios y cancelaciones). El registro pide aceptarla.
- **Productos:** viven en la tabla `products` de Supabase. Emily los edita en Panel → Productos (precio, textos, colores, tallas, etiqueta, agotado, visible, agregar nuevos). La tienda los lee al cargar; cuando la consulta falla muestra la opción de reintentar.
- **Asistencia:** en Panel → Agenda, las clases que ya empezaron muestran "Asistió" / "No vino" (y "Deshacer"). Las familias ven el registro en Mis clases → Anteriores.
- **App instalable:** `manifest.webmanifest` + íconos en `assets/` (Android: "Instalar app"; iPhone: "Agregar a pantalla de inicio").

## Recomendador con IA (clases y tienda)
Oculto por ahora (atributo `hidden` en `#rec-productos` de `index.html` y `#recomendador` de `clases.html`). Para mostrarlo, quitar `hidden` después de los dos pasos de abajo.
La página de clases (sección "¿Qué paquete me conviene?") y la tienda ("¿No sabe qué elegir?") llaman a la función `supabase/functions/recomendar`, que usa Lovable AI Gateway (modelo `openai/gpt-6-astra`).
Para activarlo:
1. `supabase secrets set LOVABLE_API_KEY=<clave de Lovable AI Gateway>`
2. `supabase functions deploy recomendar --no-verify-jwt`
Sin desplegar la función, los formularios muestran un mensaje de error y el resto del sitio funciona igual.

## Contacto, paquetes en base de datos y página de la profe
- Volver a ejecutar `supabase/schema.sql` en el SQL Editor de Supabase: crea `packages` (precios de paquetes), `recommendation_requests` (respuestas del recomendador) y `contact_messages` (formulario de contacto), con permisos para que solo la profe las lea.
- Re-desplegar la función: `supabase functions deploy recomendar --no-verify-jwt`. Usa los paquetes y productos de la base de datos; el paquete y precio final salen de la tabla, no del modelo, y solo se muestran productos que existen.
- `contacto.html`: formulario público que guarda en `contact_messages`.
- `solicitudes.html`: página privada de la profe (ingresar con la cuenta de profe en `clases.html`). También hay un botón en su panel.

### Agenda recurrente y pedidos de la tienda

En **Panel → Agenda → Agendar clase**, una serie de hasta 12 semanas conserva la hora y las personas de la primera clase. Usá **Revisar fechas** para ver los cruces y desmarcar las semanas que querés omitir. Al guardar, se vuelven a verificar todos los horarios seleccionados antes de crear la serie. Usá **Mover clase** desde el detalle de un día para cambiar una fecha del grupo. La agenda comprueba la nueva hora y conserva las reservas existentes.

En **Panel → Productos → Pedidos de la tienda** podés pausar o abrir nuevos pedidos. El catálogo y los pedidos ya recibidos siguen disponibles. Antes de abrir, revisá qué productos están visibles, sus precios y sus variantes.

### Vista semanal y comprobantes de pedidos

En **Panel → Agenda → Semana** se pueden revisar los siete días y abrir el detalle de un día para gestionar las reservas.

En **Solicitudes → Pedidos**, marcá un pedido como **Confirmado** y generá el enlace para su comprobante. El enlace es válido por 72 horas y se puede compartir por WhatsApp. Generar un nuevo enlace revoca el anterior. El cliente puede adjuntar JPG, PNG o PDF de hasta 2 MB. Revisá el archivo desde el mismo pedido y verificá el depósito antes de marcarlo como **Pagado**.

El comprobante se guarda en el bucket privado `comprobantes-pago`. La función `comprobante-pedido` se despliega con `--no-verify-jwt` y verifica el enlace temporal. El código en la URL es un secreto que solo se comparte con el cliente.

### Fotos del catálogo

En **Panel → Productos**, guardá el producto y elegí **Agregar foto principal**. El panel muestra una vista previa y reduce el tamaño antes de guardar. Acepta JPG, PNG y WebP. Cuando el producto está visible, la tienda muestra su foto en el catálogo y en el detalle.

Los archivos comerciales se guardan en el bucket público `fotos-productos` de Supabase Storage. La base guarda únicamente la ruta. El script de respaldo de la base incluye esas rutas y el respaldo semanal también copia los archivos del bucket.

### Avisos de contacto y lista de espera

La función privada `avisos-contacto` agrupa las solicitudes nuevas sin leer en un correo con el enlace al panel. El contenido de las consultas queda en Supabase. Para activarla, aplicá la migración `20261201120000_seguimiento.sql` y configurá estos secretos de Edge Functions.

- `CONTACT_ALERT_TO` es la dirección receptora que Emily quiere usar.
- `RESEND_API_KEY` es una clave de envío del dominio `correo.emilynatacion.com`.
- `CONTACT_ALERT_JOB_SECRET` es un secreto aleatorio exclusivo para la tarea programada.

Desplegá `avisos-contacto` con `--no-verify-jwt`. La función verifica el secreto de la tarea antes de consultar Supabase. Creá una tarea de Supabase Cron a las 8 a. m. y 4 p. m. de Costa Rica (`0 14,22 * * *` en UTC) con una solicitud POST a `/functions/v1/avisos-contacto`. Guardá el secreto en Vault y envialo en el encabezado `Authorization: Bearer …`. Se envía un resumen únicamente si hay solicitudes nuevas sin leer. Con esta frecuencia, el máximo es de 2 avisos al día y 62 al mes. El remitente es el mismo que usa la recuperación de contraseña. Confirmá el primer envío con una consulta de prueba y verificá la ejecución en Cron y Resend.

- [Programar Edge Functions](https://supabase.com/docs/guides/functions/schedule-functions)
- [Envío de correos con Resend](https://supabase.com/docs/guides/functions/examples/send-emails)

### Resumen semanal de clases

La tarea `emily-resumen-semanal` usa la misma función privada `avisos-contacto` y sus secretos. El lunes a las 7 a. m. de Costa Rica (`0 13 * * 1` en UTC), envía un resumen a Emily si hay clases programadas esa semana o pendientes por reprogramar. Cuenta cada horario grupal una vez y solo incluye totales y el enlace al panel.

En Supabase Cron se envía un POST a `/functions/v1/avisos-contacto?resumen=semanal` con el mismo encabezado autorizado. La tabla `weekly_class_summaries` guarda los conteos para mantener el contenido fijo en los reintentos y registrar el envío. La tarea queda a la espera de `RESEND_API_KEY` si falta ese secreto.

### Comprobación diaria de Supabase Free

GitHub Actions consulta cada mañana los productos, los paquetes y la disponibilidad pública. Cada consulta usa la clave publicable y solo solicita una fila. Revisá **Actions → Mantener Supabase activo** si alguna consulta falla o si GitHub indica que el flujo quedó deshabilitado. Si Supabase avisa de una pausa, abrí el proyecto `brazada` en su Dashboard y usá **Resume project** si ya está pausado.

- [Pausas de proyectos Free](https://supabase.com/docs/guides/platform/free-project-pausing)
- [Ejecuciones programadas en GitHub Actions](https://docs.github.com/en/actions/reference/workflows-and-actions/events-that-trigger-workflows#schedule)
