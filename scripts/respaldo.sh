#!/bin/sh
# Snapshot coherente de Postgres. El acceso de Auth y los archivos de Storage se administran aparte.
set -eu

PROJECT=zdrtfhnppwvoxnphfnkg
SUPABASE=${SUPABASE_BIN:-/opt/homebrew/bin/supabase}
PYTHON=${EMILY_BACKUP_PYTHON:-/usr/bin/python3}
BASE=${EMILY_BACKUP_DIR:-"$HOME/Respaldos/emily-natacion"}
STAMP=$(date +%Y-%m-%d-%H%M%S)
DEST="$BASE/$STAMP"
TABLES="class_types schedule plans packages profiles students bookings payments products booking_settings contact_messages recommendation_requests store_orders contact_notification_cursor weekly_class_summaries store_settings"

umask 077
mkdir -p "$BASE"
WORK=$(mktemp -d "$BASE/.pendiente.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
cd "$WORK"

{
  printf 'select jsonb_build_object('
  separator=
  for table in $TABLES; do
    printf "%s'%s',(select coalesce(jsonb_agg(to_jsonb(t)), '[]'::jsonb) from public.%s t)" "$separator" "$table" "$table"
    separator=,
  done
  printf ') as snapshot\n'
} > snapshot.sql
"$SUPABASE" db query --linked --project-ref "$PROJECT" --yes --output-format json --file snapshot.sql > supabase.json

"$PYTHON" - "$TABLES" <<'PY'
import json
from pathlib import Path
import sys

payload = json.loads(Path("supabase.json").read_text())
rows = payload["rows"] if isinstance(payload, dict) else payload
snapshot = rows[0]["snapshot"]
tables = sys.argv[1].split()
if set(snapshot) != set(tables) or not all(isinstance(snapshot[name], list) for name in tables):
    raise SystemExit("El respaldo está incompleto")
counts = {}
for name in tables:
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
