#!/bin/sh
# Respaldo coherente: tablas de negocio (Postgres), cuentas de Auth y archivos de Storage.
# Restauración: scripts/restaurar.sh. Variables opcionales:
#   EMILY_BACKUP_DB_URL      base a respaldar (cadena percent-encoded, p. ej. un Supabase local); sin ella usa el proyecto enlazado.
#   EMILY_BACKUP_API_URL     URL del API de Storage; por defecto https://<proyecto>.supabase.co.
#   EMILY_BACKUP_SERVICE_KEY clave de servicio (Storage); sin ella se lee del llavero de macOS (servicio emily-natacion-service-key).
set -eu

PROJECT=zdrtfhnppwvoxnphfnkg
SUPABASE=${SUPABASE_BIN:-/opt/homebrew/bin/supabase}
PYTHON=${EMILY_BACKUP_PYTHON:-/usr/bin/python3}
BASE=${EMILY_BACKUP_DIR:-"$HOME/Respaldos/emily-natacion"}
STAMP=$(date +%Y-%m-%d-%H%M%S)
DEST="$BASE/$STAMP"
TABLES="class_types schedule plans packages profiles students bookings payments products booking_settings contact_messages recommendation_requests store_orders contact_notification_cursor weekly_class_summaries store_settings store_order_link_history public_submission_quota"

if [ -n "${EMILY_BACKUP_DB_URL:-}" ]; then
  set -- --db-url "$EMILY_BACKUP_DB_URL"
else
  set -- --linked --project-ref "$PROJECT"
fi
API_URL=${EMILY_BACKUP_API_URL:-"https://$PROJECT.supabase.co"}
if [ -z "${EMILY_BACKUP_SERVICE_KEY:-}" ]; then
  EMILY_BACKUP_SERVICE_KEY=$(security find-generic-password -s emily-natacion-service-key -w 2>/dev/null) ||
    { echo "Falta EMILY_BACKUP_SERVICE_KEY (o la clave en el llavero)" >&2; exit 1; }
fi
export EMILY_BACKUP_SERVICE_KEY API_URL

umask 077
mkdir -p "$BASE"
WORK=$(mktemp -d "$BASE/.pendiente.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
cd "$WORK"

{
  printf 'select jsonb_build_object('
  for table in $TABLES; do
    printf "'%s',(select coalesce(jsonb_agg(to_jsonb(t)), '[]'::jsonb) from public.%s t)," "$table" "$table"
  done
  # Auth: cuentas con su hash de contraseña. Storage: solo metadatos; los archivos se bajan por el API.
  printf "'auth_users',(select coalesce(jsonb_agg(to_jsonb(t)), '[]'::jsonb) from auth.users t),"
  printf "'auth_identities',(select coalesce(jsonb_agg(to_jsonb(t)), '[]'::jsonb) from auth.identities t),"
  printf "'storage_buckets',(select coalesce(jsonb_agg(jsonb_build_object('id',id,'name',name,'public',public,'file_size_limit',file_size_limit,'allowed_mime_types',allowed_mime_types)), '[]'::jsonb) from storage.buckets),"
  printf "'storage_objects',(select coalesce(jsonb_agg(jsonb_build_object('bucket_id',bucket_id,'name',name,'mime',metadata->>'mimetype','size',metadata->>'size')), '[]'::jsonb) from storage.objects)"
  printf ') as snapshot\n'
} > snapshot.sql
"$SUPABASE" db query "$@" --yes --output-format json --file "$WORK/snapshot.sql" > supabase.json

"$PYTHON" - "$TABLES" <<'PY'
import hashlib, json, os, sys, urllib.parse, urllib.request
from pathlib import Path

payload = json.loads(Path("supabase.json").read_text())
rows = payload["rows"] if isinstance(payload, dict) else payload
snapshot = rows[0]["snapshot"]
tables = sys.argv[1].split()
extra = ["auth_users", "auth_identities", "storage_buckets", "storage_objects"]
if set(snapshot) != set(tables + extra) or not all(isinstance(v, list) for v in snapshot.values()):
    raise SystemExit("El respaldo está incompleto")

# Archivos de Storage: se descargan, se miden y se registran con su SHA-256.
key = os.environ["EMILY_BACKUP_SERVICE_KEY"]
api = os.environ["API_URL"].rstrip("/")
objects = []
for obj in snapshot["storage_objects"]:
    parts = obj["name"].split("/")
    if obj["name"].startswith("/") or ".." in parts or obj["bucket_id"] in ("", ".", ".."):
        raise SystemExit("Nombre de archivo no permitido en Storage")
    url = f"{api}/storage/v1/object/{urllib.parse.quote(obj['bucket_id'])}/{urllib.parse.quote(obj['name'])}"
    request = urllib.request.Request(url, headers={"Authorization": "Bearer " + key, "apikey": key})
    with urllib.request.urlopen(request, timeout=60) as response:
        data = response.read()
    if obj["size"] is not None and int(obj["size"]) != len(data):
        raise SystemExit(f"Tamaño distinto al descargar {obj['bucket_id']}/{obj['name']}")
    target = Path("storage", obj["bucket_id"], *parts)
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_bytes(data)
    objects.append({**obj, "bytes": len(data), "sha256": hashlib.sha256(data).hexdigest()})
snapshot["storage_objects"] = sorted(objects, key=lambda o: (o["bucket_id"], o["name"]))

counts = {}
for name in tables + extra:
    data = snapshot[name]
    target = Path(f"{name}.json")
    target.write_text(json.dumps(data, ensure_ascii=False, indent=1) + "\n")
    if json.loads(target.read_text()) != data:
        raise SystemExit(f"No se pudo verificar {name}")
    counts[name] = len(data)
Path("conteos.json").write_text(json.dumps(counts, indent=1) + "\n")
PY

rm -f snapshot.sql supabase.json
cd "$BASE"
test ! -e "$DEST"
mv "$WORK" "$DEST"
echo "Respaldo verificado en $DEST"

# Conserva los 12 respaldos completos más recientes.
"$PYTHON" - "$BASE" <<'PY_ROTACION'
from pathlib import Path
import re
import shutil
import sys

base = Path(sys.argv[1])
complete = sorted(p for p in base.iterdir() if p.is_dir() and not p.is_symlink()
                  and re.fullmatch(r"20[0-9]{2}-[0-9]{2}-[0-9]{2}(?:-[0-9]{6})?", p.name)
                  and ((p / "conteos.json").exists() or (p / "profiles.json").exists()))
for folder in complete[:-12]:
    shutil.rmtree(folder)
PY_ROTACION
