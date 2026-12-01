#!/bin/bash
# Копирует экспортированную модель в Application Support приложения.
# Использование: tools/install_model.sh [папка_модели]
# По умолчанию берётся tools/out/multilingual_v2_rnnt.
# На APFS копирование делается клоном (cp -c), место на диске не удваивается.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="${1:-$HERE/out/multilingual_v2_rnnt}"
DEST="$HOME/Library/Application Support/Qaztribber-Mac-ML2/models/multilingual_v2_rnnt"

if [ ! -f "$SRC/manifest.json" ]; then
  echo "Не найден $SRC/manifest.json. Сначала запустите tools/export_model.py." >&2
  exit 1
fi

mkdir -p "$DEST"
# Удаляем только то, что было в папке модели, чтобы не оставались старые файлы.
find "$DEST" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
cd "$SRC"
find . -type f ! -name '.*' | while read -r f; do
  mkdir -p "$DEST/$(dirname "$f")"
  cp -c "$f" "$DEST/$f" 2>/dev/null || cp "$f" "$DEST/$f"
done

echo "Проверка sha256…"
"$HERE/.venv/bin/python" - "$DEST" <<'EOF'
import hashlib, json, sys, pathlib
root = pathlib.Path(sys.argv[1])
manifest = json.loads((root / "manifest.json").read_text())
bad = []
for name, digest in manifest["files"].items():
    h = hashlib.sha256()
    with open(root / name, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    if h.hexdigest() != digest:
        bad.append(name)
if bad:
    print("Повреждены файлы:", ", ".join(bad), file=sys.stderr)
    sys.exit(1)
print(f"Модель установлена: {root}")
EOF
