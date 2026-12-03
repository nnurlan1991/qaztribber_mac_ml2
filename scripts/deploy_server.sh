#!/bin/bash
# Выкладка на qaztribber.aidi-lab.kz: запасное зеркало модели и страницы продуктов /macos/ и /windows/.
# Главная страница: старая копия сохраняется рядом как index.html.bak-<дата>.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SSH=(ssh -o BatchMode=yes -i "$HOME/.ssh/ai_project1")
HOST=ai@46.224.176.8
WEB=/var/www/qaztribber

"${SSH[@]}" "$HOST" "mkdir -p $WEB/models/macos-native/v1 $WEB/macos $WEB/windows && cp $WEB/index.html $WEB/index.html.bak-\$(date +%Y%m%d%H%M)"
rsync -a --partial --progress -e "${SSH[*]}" "$ROOT/tools/out/dist/multilingual_v2_rnnt/" "$HOST:$WEB/models/macos-native/v1/"
rsync -a -e "${SSH[*]}" "$ROOT/site/macos/" "$HOST:$WEB/macos/"
rsync -a -e "${SSH[*]}" "$ROOT/site/windows/" "$HOST:$WEB/windows/"
rsync -a -e "${SSH[*]}" "$ROOT/site/index.html" "$HOST:$WEB/index.html"
for u in / /macos/ /macos/icon.png /windows/ /windows/icon.png /models/macos-native/v1/manifest.json; do
  printf '%s  %s\n' "$(curl -s -o /dev/null -w '%{http_code}' "https://qaztribber.aidi-lab.kz$u")" "$u"
done
