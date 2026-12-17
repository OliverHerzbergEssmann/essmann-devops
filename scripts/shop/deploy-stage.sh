#!/usr/bin/env bash
#
# Server-Teil des Stage-Deploys. Läuft AUF dem Stage-Server (herzberg), gestartet per `ops shop:deploy stage`,
# das vorher main -> stage gemergt und gepusht hat und diese Datei bei jedem Aufruf hochlädt.
# Ersetzt /usr/local/bin/deploy-stage (root-owned; kannte das EssmannFaq-Submodule nicht).
#
# Umgebung (setzt ops aus config/environments.yaml): CHECKOUT, ROOT, BRANCH, URL, MARKER_DIR
set -euo pipefail

CHECKOUT="${CHECKOUT:-/home/herzberg/monorepo}"
ROOT="${ROOT:-/var/www/shopware}"
BRANCH="${BRANCH:-stage}"
URL="${URL:-http://essmann-shop.essmann.intern}"
MARKER_DIR="${MARKER_DIR:-$HOME/.essmann-ops/shop}"
PLUGINS="$ROOT/custom/plugins"
# Vorgänger des Essmann Themes: nur für den einmaligen Theme-Wechsel, danach entfernen
PREVIOUS_THEME="WebLabels"
PHP=$(command -v php)
console() { sudo -u www-data "$PHP" "$ROOT/bin/console" "$@"; }

if [ -t 1 ]; then C_STEP=$'\033[1;34m'; C_OK=$'\033[1;32m'; C_END=$'\033[0m'; else C_STEP=''; C_OK=''; C_END=''; fi
step() { printf '\n%s==> %s%s\n' "$C_STEP" "$1" "$C_END"; }

# Core-Migrationen nach einem Core-Update (composer install mit neuem Core), vor Cache-Kette und Opcache-Reset.
# Idempotent; Post-Update-Ereignisse nur, wenn Migrationen liefen. Begründung: deploy-live.sh, migrate_core.
migrate_core() {
  local out
  out=$(console database:migrate core --all 2>&1) || { printf '%s\n' "$out" >&2; printf '\nFEHLER: Core-Migrationen fehlgeschlagen.\n' >&2; exit 1; }
  echo "  core: $(grep -Eo 'Migrated +[0-9]+ out of [0-9]+' <<<"$out" | tr -s ' ' | head -1 || true)"
  if grep -Eq 'Migrated +[1-9][0-9]* out of' <<<"$out"; then
    echo "  Core-Migrationen gelaufen: Post-Update-Ereignisse nachholen"
    console system:update:finish --skip-migrations --skip-asset-build
  fi
}

step "Git: $BRANCH in $CHECKOUT holen (inkl. Submodule)"
cd "$CHECKOUT"
git fetch origin
git checkout "$BRANCH"
git pull --ff-only origin "$BRANCH"
git submodule update --init --recursive
SHA=$(git rev-parse --short HEAD)
OLD_VERSION=$(php -r 'echo json_decode(@file_get_contents($argv[1]), true)["version"] ?? "";' -- "$PLUGINS/ShopPlugin/composer.json")
NEW_VERSION=$(php -r 'echo json_decode(@file_get_contents($argv[1]), true)["version"] ?? "";' -- "$CHECKOUT/custom/plugins/ShopPlugin/composer.json")
# Welches Theme bringt der ausgecheckte Stand mit? Bis der Theme-Branch auf allen Branches ist, kann ein Deploy
# (z. B. ein Hotfix) noch das Vorgänger-Theme enthalten. Dann läuft alles wie früher, ohne Theme-Wechsel.
if [ -f "$CHECKOUT/custom/plugins/EssmannTheme/composer.json" ]; then THEME=EssmannTheme; else THEME="$PREVIOUS_THEME"; fi
# Leer, solange das Theme auf dem Ziel noch nicht liegt: dann installiert es der Theme-Wechsel unten.
OLD_THEME_VERSION=$(php -r 'echo json_decode(@file_get_contents($argv[1]), true)["version"] ?? "";' -- "$PLUGINS/$THEME/composer.json" 2>/dev/null)
NEW_THEME_VERSION=$(php -r 'echo json_decode(@file_get_contents($argv[1]), true)["version"] ?? "";' -- "$CHECKOUT/custom/plugins/$THEME/composer.json" 2>/dev/null)
echo "Stand $SHA, ShopPlugin $OLD_VERSION -> $NEW_VERSION, $THEME ${OLD_THEME_VERSION:-neu} -> $NEW_THEME_VERSION"

step "Plugins nach $PLUGINS kopieren"
for plugin in "$THEME" ShopPlugin EssmannFaq; do
  echo "  $plugin"
  rm -rf "${PLUGINS:?}/$plugin/"
  rsync -a --info=stats0,flist0 --delete --delete-excluded --exclude=vendor --exclude=.git --exclude=node_modules \
    --exclude=.claude --exclude=AGENTS.md --no-group --no-owner \
    "$CHECKOUT/custom/plugins/$plugin/" "$PLUGINS/$plugin/"
done

step "Composer install"
cd "$ROOT"
composer install --no-interaction --optimize-autoloader --no-scripts

step "Plugins und Migrationen"
console plugin:refresh --quiet
# Erst den Container neu bauen: plugin:update kompiliert das Theme, und das lief mit dem alten Container
# (neue Konstruktor-Argumente in services.yaml) in "Too few arguments" (Live 04.11.2026, Code war da schon kopiert).
console cache:clear
migrate_core
# Übergang (mit dem Block "Theme-Wechsel" unten entfernen): Plugin-Konfiguration des Vorgänger-Themes VOR plugin:update
# übernehmen. plugin:update speichert für neue Felder den Standardwert, danach gälte der Schlüssel als gesetzt
# (Stage 17.12.2026: Mindestbestellwert 50 statt 100).
if [ "$THEME" = EssmannTheme ]; then
  console essmann:theme:takeover "$PREVIOUS_THEME" --config-domain="$PREVIOUS_THEME.config" --config-only --apply
fi
if [ -n "$NEW_VERSION" ] && [ "$OLD_VERSION" != "$NEW_VERSION" ]; then
  echo "  neue ShopPlugin-Version: plugin:update Essmann"
  console plugin:update Essmann
fi
console database:migrate --all Essmann
# Neue Scheduled Tasks trägt Shopware nur bei plugin:update/-activate oder system:update:finish ein. Bei gleicher
# ShopPlugin-Version und ohne Core-Migrationen passiert keins davon: Am 12.11.2026 fehlte nach dem Deploy der neue
# Task essmann.kern_availability_sync. Ohne neue Tasks ändert der Aufruf nichts, hängende "queued"-Tasks setzt er
# wieder auf "scheduled", von Hand deaktivierte bleiben aus.
console scheduled-task:register

if [ -n "$OLD_THEME_VERSION" ] && [ "$OLD_THEME_VERSION" != "$NEW_THEME_VERSION" ]; then
  echo "  neue Theme-Version: plugin:update $THEME"
  console plugin:update "$THEME"
fi

# Übergang, bis Live auf dem Essmann Theme läuft (danach diesen Block entfernen): Vorgänger-Theme übergeben.
# Der Befehl kopiert Theme-Werte und Plugin-Konfiguration und weist die Verkaufskanäle zu; ohne Vorgänger ändert er nichts.
if [ "$THEME" = EssmannTheme ]; then
  step "Theme-Wechsel auf EssmannTheme (einmalig)"
  console plugin:install --activate EssmannTheme
  console essmann:theme:takeover "$PREVIOUS_THEME" --config-domain="$PREVIOUS_THEME.config" --apply --remove-old
  if [ -d "${PLUGINS:?}/$PREVIOUS_THEME" ]; then
    echo "  entferne alten Theme-Ordner $PREVIOUS_THEME"
    rm -rf "${PLUGINS:?}/$PREVIOUS_THEME"
    console plugin:refresh --quiet
  fi
fi

step "Cache, Assets, Theme (Reihenfolge ist Absicht, siehe DEPLOYMENT.md)"
console cache:clear
console assets:install
console theme:refresh || true
console theme:compile --active-only
console cache:clear
console cache:pool:clear cache.object cache.http cache.tags

step "PHP-Opcache über alle FPM-Worker leeren"
for i in $(seq 1 30); do curl -sk -o /dev/null "$URL/clear_cache.php"; done

mkdir -p "$MARKER_DIR"
printf 'at=%s\nby=%s\nsha=%s\nbranch=%s\nversion=%s\n' "$(date '+%Y-%m-%d %H:%M')" "$(whoami)" "$SHA" "$BRANCH" "$NEW_VERSION" > "$MARKER_DIR/last-deploy"

printf '\n%sStage deployt: %s (ShopPlugin %s).%s\n' "$C_OK" "$SHA" "$NEW_VERSION" "$C_END"
