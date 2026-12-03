#!/bin/sh
# Restaura un respaldo de scripts/respaldo.sh (tablas, cuentas de Auth y archivos de Storage) en un Supabase VACÍO
# que ya tiene supabase/schema.sql aplicado, y verifica que todo coincida con el respaldo.
# Uso: EMILY_RESTORE_DB_URL=... EMILY_RESTORE_API_URL=... EMILY_RESTORE_SERVICE_KEY=... scripts/restaurar.sh <carpeta-del-respaldo>
#   DB_URL: cadena de conexión percent-encoded del destino (Supabase local o proyecto nuevo).
#   EMILY_RESTORE_FORCE=1 permite destino con datos (los reemplaza) o el proyecto de producción.
set -eu

SRC=${1:?Indicá la carpeta del respaldo}
: "${EMILY_RESTORE_DB_URL:?Falta EMILY_RESTORE_DB_URL}" "${EMILY_RESTORE_API_URL:?Falta EMILY_RESTORE_API_URL}" "${EMILY_RESTORE_SERVICE_KEY:?Falta EMILY_RESTORE_SERVICE_KEY}"
SUPABASE=${SUPABASE_BIN:-/opt/homebrew/bin/supabase}
PYTHON=${EMILY_BACKUP_PYTHON:-/usr/bin/python3}
HERE=$(cd "$(dirname "$0")" && pwd)
test -f "$SRC/conteos.json" -a -f "$SRC/auth_users.json" || { echo "No parece un respaldo completo: $SRC" >&2; exit 1; }
case "$EMILY_RESTORE_DB_URL $EMILY_RESTORE_API_URL" in
  *zdrtfhnppwvoxnphfnkg*) test "${EMILY_RESTORE_FORCE:-}" = 1 || { echo "El destino es producción; usá EMILY_RESTORE_FORCE=1 solo si es intencional" >&2; exit 1; } ;;
esac

umask 077
CHECK=$(mktemp -d)
trap 'rm -rf "$CHECK"' EXIT

SUPABASE="$SUPABASE" "$PYTHON" - "$SRC" <<'PY'
import json, os, secrets, subprocess, sys, tempfile, urllib.error, urllib.parse, urllib.request
from pathlib import Path

src = Path(sys.argv[1])
db, api, key = os.environ["EMILY_RESTORE_DB_URL"], os.environ["EMILY_RESTORE_API_URL"].rstrip("/"), os.environ["EMILY_RESTORE_SERVICE_KEY"]
force = os.environ.get("EMILY_RESTORE_FORCE") == "1"
tables = [f"public.{t}" for t in "class_types schedule plans packages profiles students bookings payments products booking_settings contact_messages recommendation_requests store_orders contact_notification_cursor weekly_class_summaries store_settings".split()]
added_tables = ("store_order_link_history", "public_submission_quota")
tables.extend(f"public.{t}" for t in added_tables)
counts = json.loads((src / "conteos.json").read_text())

def query(sql):
    # db query ejecuta un solo comando por archivo: todo va dentro de un bloque DO (una transacción).
    with tempfile.NamedTemporaryFile("w", suffix=".sql", delete=False) as f:
        f.write(sql)
    try:
        out = subprocess.run([os.environ["SUPABASE"], "db", "query", "--db-url", db, "--yes", "--output-format", "json", "--file", f.name],
                             capture_output=True, text=True)
    finally:
        os.unlink(f.name)
    if out.returncode:
        sys.exit("Falló la consulta al destino: " + (out.stdout + out.stderr)[-800:])
    if not out.stdout.lstrip().startswith(("{", "[")):  # DO no devuelve filas
        return []
    payload = json.loads(out.stdout)
    return payload["rows"] if isinstance(payload, dict) else payload

# 1. El destino debe tener el esquema y estar vacío (salvo que se fuerce).
have = query("select count(*) as pub from information_schema.tables "
             "where table_schema='public' and table_name in ('profiles','store_orders','bookings')")[0]
if int(have["pub"]) != 3:
    sys.exit("Al destino le falta el esquema: aplicá supabase/schema.sql primero")
busy = query("select (select count(*) from auth.users) + (select count(*) from public.profiles) + (select count(*) from public.students) "
             "+ (select count(*) from public.bookings) + (select count(*) from public.payments) + (select count(*) from public.store_orders) "
             "+ (select count(*) from public.contact_messages) as n")[0]["n"]
if int(busy) and not force:
    sys.exit("El destino ya tiene datos; usá un proyecto vacío (o EMILY_RESTORE_FORCE=1 para reemplazarlos)")

# 2. Columnas insertables del destino (se omiten las generadas) y secuencias.
meta = query("select table_schema||'.'||table_name as t, column_name as c, (is_generated <> 'NEVER') as gen, "
             "pg_get_serial_sequence(table_schema||'.'||table_name, column_name) as seq "
             "from information_schema.columns where (table_schema, table_name) in "
             "(('auth','users'),('auth','identities')" + "".join(f",('public','{t[7:]}')" for t in tables) + ")")
cols, seqs = {}, []
for m in meta:
    if not m["gen"]:
        cols.setdefault(m["t"], []).append(m["c"])
    if m["seq"]:
        seqs.append((m["t"], m["c"]))

# 3. El alta recibe metadatos vacíos para no revalidar cuentas históricas. En la misma transacción recuperamos
#    sus metadatos originales y sustituimos los perfiles provisionales por los del respaldo.
body, tag = ["delete from auth.users;"], "r" + secrets.token_hex(6)
def load(name):
    file_name = name.replace("public.", "").replace(".", "_")
    if file_name in added_tables and file_name not in counts and not (src / f"{file_name}.json").exists():
        return
    rows = json.loads((src / f"{file_name}.json").read_text())
    if not rows:
        return
    use = [c for c in cols[name] if c in rows[0]]
    lst = ", ".join(f'"{c}"' for c in use)
    blob = json.dumps(rows, ensure_ascii=False)
    assert f"${tag}$" not in blob
    source = f"jsonb_populate_recordset(null::{name}, ${tag}${blob}${tag}$::jsonb)"
    restore_metadata = name == "auth.users" and "raw_user_meta_data" in use
    values = lst.replace('"raw_user_meta_data"', "'{}'::jsonb") if restore_metadata else lst
    body.append(f"insert into {name} ({lst}) overriding system value select {values} from {source};")
    if restore_metadata:
        body.append(f"update auth.users u set raw_user_meta_data = b.raw_user_meta_data from {source} b where u.id = b.id;")
for name in ("auth.users", "auth.identities"):
    load(name)
body += [f"alter table {t} disable trigger user;" for t in tables]
body.append("truncate " + ", ".join(tables) + ";")
for name in tables:
    load(name)
body += [f"alter table {t} enable trigger user;" for t in tables]
for t, c in seqs:
    if t in tables:
        body.append(f"perform setval(pg_get_serial_sequence('{t}','{c}'), greatest((select coalesce(max(\"{c}\"),1) from {t}),1));")
query("do $restaurar$ begin\n" + "\n".join(body) + "\nend $restaurar$;")
print("Tablas y cuentas restauradas")

# 4. Storage: buckets (crear o actualizar) y archivos con su tipo original.
def call(method, path, payload=None, headers=None):
    h = {"Authorization": "Bearer " + key, "apikey": key, **(headers or {})}
    data = payload if isinstance(payload, bytes) else (json.dumps(payload).encode() if payload is not None else None)
    if data is not None and not isinstance(payload, bytes):
        h["Content-Type"] = "application/json"
    with urllib.request.urlopen(urllib.request.Request(api + path, data=data, method=method, headers=h), timeout=60) as r:
        return r.read()

for b in json.loads((src / "storage_buckets.json").read_text()):
    try:
        call("POST", "/storage/v1/bucket", b)
    except urllib.error.HTTPError:
        call("PUT", "/storage/v1/bucket/" + urllib.parse.quote(b["id"]), {k: v for k, v in b.items() if k not in ("id", "name")})
for o in json.loads((src / "storage_objects.json").read_text()):
    parts = o["name"].split("/")
    if o["name"].startswith("/") or ".." in parts:
        sys.exit("Nombre de archivo no permitido en el respaldo")
    data = Path(src, "storage", o["bucket_id"], *parts).read_bytes()
    call("POST", f"/storage/v1/object/{urllib.parse.quote(o['bucket_id'])}/{urllib.parse.quote(o['name'])}", data,
         {"Content-Type": o["mime"] or "application/octet-stream", "x-upsert": "true"})
print("Archivos de Storage restaurados")
PY

# 5. Verificación: se respalda el destino con el mismo script y se compara contra el respaldo original.
EMILY_BACKUP_DB_URL="$EMILY_RESTORE_DB_URL" EMILY_BACKUP_API_URL="$EMILY_RESTORE_API_URL" \
  EMILY_BACKUP_SERVICE_KEY="$EMILY_RESTORE_SERVICE_KEY" EMILY_BACKUP_DIR="$CHECK" sh "$HERE/respaldo.sh" > /dev/null
"$PYTHON" - "$SRC" "$CHECK" <<'PY'
import json, sys
from pathlib import Path

src = Path(sys.argv[1])
new = next(p for p in Path(sys.argv[2]).iterdir() if p.name[:2] == "20")
bad = []
counts_a, counts_b = (json.loads((d / "conteos.json").read_text()) for d in (src, new))
added_tables = {"store_order_link_history", "public_submission_quota"}
legacy = counts_a.keys().isdisjoint(added_tables)

def canon(path):
    rows = json.loads(path.read_text())
    if legacy and path.name == "profiles.json":
        for row in rows:
            row.setdefault("privacy_version", None)
            row.setdefault("privacy_accepted_at", None)
    return sorted(json.dumps(row, sort_keys=True) for row in rows)

for name in added_tables - counts_a.keys():
    if not (src / f"{name}.json").exists():
        counts_a[name] = 0
for f in sorted(src.glob("*.json")):
    if f.name == "conteos.json":
        continue
    # Los archivos cuentan por su SHA-256 (storage_objects.json); las filas, por su contenido exacto.
    if canon(f) != canon(new / f.name):
        bad.append(f.name)
for k in sorted(counts_a):
    print(f"{k:30} {counts_a[k]:>4} -> {counts_b.get(k)}")
if counts_a != counts_b or bad:
    sys.exit(f"LA RESTAURACIÓN NO COINCIDE: {bad or 'conteos'}")
print("Verificado: cuentas, filas, referencias y archivos coinciden con el respaldo")
PY
