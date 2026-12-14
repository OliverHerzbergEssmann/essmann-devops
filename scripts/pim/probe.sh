#!/usr/bin/env bash
# Liest den Zustand einer PIM-Installation und gibt key=value-Zeilen aus. Ändert nichts.
# Umgebung: ROOT, PHP (PHP-Aufruf), CHECKOUT (optional), MARKER_DIR (ungenutzt, das PIM schreibt keine ops-Marker)
# Lokal (ddev auf dem Mac) und auf dem NUC verschieden: dort deployt Deployer aus GitHub Actions, ROOT ist .../current,
# der Release-Verlauf steht in ../.dep/releases (Zeitstempel,Nummer), einen Git-Checkout gibt es nicht.
set -u
cd "$ROOT" 2>/dev/null || { echo "error=Wurzel fehlt: $ROOT"; exit 0; }
SQL='SELECT ROUND(SUM(data_length+index_length)/1048576,1) FROM information_schema.tables WHERE table_schema=DATABASE()'
echo "php=$($PHP -r 'echo PHP_VERSION;' 2>/dev/null | tail -1)"
echo "symfony=$(php -r '$l=json_decode(file_get_contents("composer.lock"),true); foreach ($l["packages"] as $p) { if ($p["name"]==="symfony/framework-bundle") { echo ltrim($p["version"],"v"); } }' 2>/dev/null | tail -1)"
echo "lock=$(php -r 'echo substr(md5_file("composer.lock"),0,8);' 2>/dev/null | tail -1)"
echo "migrations_pending=$($PHP bin/console doctrine:migrations:status --no-interaction 2>/dev/null | awk -F'|' '$3 ~ /^ *New *$/ { gsub(/ /, "", $4); print $4 }' | tail -1)"
if command -v ddev >/dev/null 2>&1; then
  # ddev reicht Argumente durch eine zweite Shell, Klammern im SQL überleben das nur über ddev mysql
  echo "db_size=$(ddev mysql -N -B -e "$SQL" 2>/dev/null | tail -1)"
  echo "worker=$(ddev exec supervisorctl status webextradaemons:messenger 2>/dev/null | awk '{ print tolower($2) }' | tail -1)"
else
  echo "db_size=$($PHP bin/console dbal:run-sql "$SQL" 2>/dev/null | grep -Eo '[0-9]+(\.[0-9]+)?' | tail -1)"
  echo "worker=$(systemctl is-active essmann-pim-worker.service 2>/dev/null)"
  releases="$(dirname "$ROOT")/.dep/releases"
  if [ -f "$releases" ]; then
    last="$(tail -n 1 "$releases")"
    stamp="${last%%,*}"
    echo "deploy_at=${stamp:0:4}-${stamp:4:2}-${stamp:6:2} ${stamp:8:2}:${stamp:10:2}"
    echo "deploy_release=${last##*,}"
  fi
fi
if [ -n "${CHECKOUT:-}" ] && [ -d "$CHECKOUT/.git" ]; then
  echo "checkout_sha=$(git -C "$CHECKOUT" rev-parse --short HEAD 2>/dev/null)"
  echo "checkout_branch=$(git -C "$CHECKOUT" branch --show-current 2>/dev/null)"
  echo "checkout_date=$(git -C "$CHECKOUT" log -1 --format=%cs 2>/dev/null)"
  echo "checkout_dirty=$(git -C "$CHECKOUT" status --porcelain 2>/dev/null | wc -l | tr -d ' ')"
fi
exit 0
