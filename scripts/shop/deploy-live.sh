#!/usr/bin/env bash
#
# Server-Teil des Live-Deploys. Läuft AUF dem Live-Server (Shell-User web225), gestartet per
# `ops shop:deploy live`, das vorher den passenden e2e-Lauf gegen Stage (Schnell-Set oder volle Suite, siehe
# src/Shell/ReleaseScope.php) grün gesehen, release gepusht, das Live-DB-Backup gezogen und diese Datei hochgeladen hat.
# Setzt den manuellen Ablauf aus DEPLOYMENT.md ("Live-Deploy") Schritt für Schritt um.
#
# Umgebung (setzt ops): CHECKOUT, ROOT, BRANCH, URL, MARKER_DIR, GIT_SSH_COMMAND,
#   WITH_CATEGORY_CONTENT (0/1), SMOKE_LISTING_PATH, SMOKE_PRODUCT_PATH,
#   BACKUP_KEEP (so viele Plugin-Backups bleiben im Home stehen, leer = keins wird gelöscht)
set -euo pipefail

CHECKOUT="${CHECKOUT:-$HOME/essmann-shop-release}"
ROOT="${ROOT:-/var/www/clients/client80/web225/web}"
BRANCH="${BRANCH:-release}"
URL="${URL:-https://www.essmann-shop.com}"
MARKER_DIR="${MARKER_DIR:-$HOME/.essmann-ops/shop}"
WITH_CATEGORY_CONTENT="${WITH_CATEGORY_CONTENT:-0}"
SMOKE_LISTING_PATH="${SMOKE_LISTING_PATH:-/industriewaagen/}"
SMOKE_PRODUCT_PATH="${SMOKE_PRODUCT_PATH:-}"
BACKUP_KEEP="${BACKUP_KEEP:-}"
export GIT_SSH_COMMAND="${GIT_SSH_COMMAND:-ssh -i $HOME/.ssh/id_ed25519_github_live -i $HOME/.ssh/id_ed25519_gitlab_essmannfaq -o IdentitiesOnly=yes}"
PLUGINS="$ROOT/custom/plugins"
# Vorgänger des Essmann Themes: nur für den einmaligen Theme-Wechsel, danach entfernen
PREVIOUS_THEME="WebLabels"
console() { php "$ROOT/bin/console" "$@" 2> >(grep -v 'JIT is incompatible' >&2); }

if [ -t 1 ]; then C_STEP=$'\033[1;34m'; C_WARN=$'\033[1;33m'; C_OK=$'\033[1;32m'; C_END=$'\033[0m'; else C_STEP=''; C_WARN=''; C_OK=''; C_END=''; fi
step() { printf '\n%s==> %s%s\n' "$C_STEP" "$1" "$C_END"; }
warn() { printf '%sWARNUNG: %s%s\n' "$C_WARN" "$1" "$C_END" >&2; }
fail() { printf '\n\033[1;31mFEHLER: %s\033[0m\n' "$1" >&2; exit 1; }

clear_pools() { console cache:pool:clear cache.object cache.http cache.tags; }
reset_opcache() {
  # Ein Aufruf trifft nur den einen FPM-Worker, der ihn bedient: deshalb 30x (DEPLOYMENT.md, Schritt 8).
  php -r 'file_put_contents($argv[1] . "/public/_oc.php", "<?php opcache_reset(); echo \"OK\";");' -- "$ROOT"
  for i in $(seq 1 30); do curl -sk -o /dev/null "$URL/_oc.php"; done
  rm -f "$ROOT/public/_oc.php"
}

# Core-Migrationen nach einem Core-Update (composer u). Ohne sie läuft neuer Code gegen das alte Schema: Live 09.11.2026,
# Spalte product.guarantee_terms_media_id fehlte, jeder Import/Export brach ab, die Storefront lief nur mit altem
# Opcache-Bytecode weiter. Deshalb VOR der Cache-Kette und dem Opcache-Reset (ein Reset vorher bricht die Storefront).
# Idempotent: ohne offene Migrationen meldet Shopware "Migrated 0 out of 0", dann passiert nichts weiter.
# Bewusst nicht pauschal system:update:finish: das meldet Migrationsfehler nur als Warnung (Exit 0) und kompiliert die
# Themes aller Sales Channels. Seine Post-Update-Ereignisse (von Migrationen vorgemerkte Indexer, neue Scheduled Tasks,
# ES-Mapping, .htaccess zwischen den Shopware-Markern) laufen nur, wenn wirklich Migrationen gelaufen sind.
migrate_core() {
  local out
  out=$(console database:migrate core --all 2>&1) || { printf '%s\n' "$out" >&2; fail "Core-Migrationen fehlgeschlagen. Cache und Opcache sind unverändert, Storefront läuft auf dem alten Bytecode weiter."; }
  echo "  core: $(grep -Eo 'Migrated +[0-9]+ out of [0-9]+' <<<"$out" | tr -s ' ' | head -1 || true)"
  if grep -Eq 'Migrated +[1-9][0-9]* out of' <<<"$out"; then
    echo "  Core-Migrationen gelaufen: Post-Update-Ereignisse nachholen"
    console system:update:finish --skip-migrations --skip-asset-build
  fi
}

step "Git: $BRANCH in $CHECKOUT holen (inkl. Submodule)"
[ -d "$CHECKOUT/.git" ] || fail "$CHECKOUT ist kein Git-Checkout."
cd "$CHECKOUT"
git fetch origin
git checkout "$BRANCH"
git pull --ff-only origin "$BRANCH"
git submodule update --init --recursive
SHA=$(git rev-parse --short HEAD)
OLD_VERSION=$(php -r 'echo json_decode(@file_get_contents($argv[1]), true)["version"] ?? "";' -- "$PLUGINS/ShopPlugin/composer.json" 2>/dev/null)
NEW_VERSION=$(php -r 'echo json_decode(@file_get_contents($argv[1]), true)["version"] ?? "";' -- "$CHECKOUT/custom/plugins/ShopPlugin/composer.json" 2>/dev/null)
# Welches Theme bringt der ausgecheckte Stand mit? Bis der Theme-Branch auf allen Branches ist, kann ein Deploy
# (z. B. ein Hotfix) noch das Vorgänger-Theme enthalten. Dann läuft alles wie früher, ohne Theme-Wechsel.
if [ -f "$CHECKOUT/custom/plugins/EssmannTheme/composer.json" ]; then THEME=EssmannTheme; else THEME="$PREVIOUS_THEME"; fi
# Leer, solange das Theme auf dem Ziel noch nicht liegt: dann installiert es der Theme-Wechsel unten.
OLD_THEME_VERSION=$(php -r 'echo json_decode(@file_get_contents($argv[1]), true)["version"] ?? "";' -- "$PLUGINS/$THEME/composer.json" 2>/dev/null)
NEW_THEME_VERSION=$(php -r 'echo json_decode(@file_get_contents($argv[1]), true)["version"] ?? "";' -- "$CHECKOUT/custom/plugins/$THEME/composer.json" 2>/dev/null)
echo "Stand $SHA, ShopPlugin $OLD_VERSION -> $NEW_VERSION, $THEME ${OLD_THEME_VERSION:-neu} -> $NEW_THEME_VERSION"

step "Plugin-Ordner sichern"
BACKUP="$HOME/plugins-backup-$(date +%F-%H%M).tar.gz"
# Nur vorhandene Ordner sichern: beim Theme-Wechsel gibt es zuerst nur den Vorgänger, danach nur EssmannTheme.
BACKUP_DIRS=()
for plugin in EssmannTheme "$PREVIOUS_THEME" ShopPlugin EssmannFaq; do
  if [ -d "$ROOT/custom/plugins/$plugin" ]; then BACKUP_DIRS+=("custom/plugins/$plugin"); fi
done
tar czf "$BACKUP" -C "$ROOT" "${BACKUP_DIRS[@]}"
echo "  $BACKUP"
# Nur die neuesten BACKUP_KEEP behalten, sonst läuft das Home voll (Olli, 30.11.2026: drei reichen). Erfasst auch
# die älteren Namen ohne Uhrzeit (plugins-backup-JJJJ-MM-TT.tar.gz aus dem Handablauf); "-" sortiert vor ".", ein
# Name mit Uhrzeit gilt also als älter als der ohne vom selben Tag. Das ist egal, solange es mehr als ein Tag ist.
case "$BACKUP_KEEP" in
  '') ;;
  *[!0-9]*|0) warn "BACKUP_KEEP muss eine Zahl ab 1 sein, war '$BACKUP_KEEP'. Keine Plugin-Backups gelöscht." ;;
  *)
    ls -1 "$HOME" | { grep -E '^plugins-backup-[0-9]{4}-[0-9]{2}-[0-9]{2}(-[0-9]{4})?\.tar\.gz$' || true; } | LC_ALL=C sort | head -n -"$BACKUP_KEEP" \
      | while IFS= read -r name; do echo "  lösche altes Plugin-Backup: $name"; rm -f -- "$HOME/$name"; done
    ;;
esac

step "Unterschiede zum laufenden Stand"
for plugin in "$THEME" ShopPlugin EssmannFaq; do
  # diff endet bei Unterschieden mit 1; unter pipefail wuerde das den Deploy abbrechen
  changed=$({ diff -rq -x vendor -x .git -x node_modules -x .claude -x AGENTS.md "$CHECKOUT/custom/plugins/$plugin/" "$PLUGINS/$plugin/" 2>/dev/null || true; } | wc -l | tr -d ' ')
  echo "  $plugin: $changed Datei(en) anders"
done

step "Plugins nach $PLUGINS kopieren"
cd "$ROOT"
rsync -a --info=stats0,flist0 --delete --exclude=.claude --exclude=AGENTS.md "$CHECKOUT/custom/plugins/$THEME/" "$PLUGINS/$THEME/"
rsync -a --info=stats0,flist0 --delete --exclude=.claude --exclude=AGENTS.md "$CHECKOUT/custom/plugins/ShopPlugin/" "$PLUGINS/ShopPlugin/"
rsync -a --info=stats0,flist0 --delete --delete-excluded --exclude=vendor --exclude=.git --no-group --no-owner "$CHECKOUT/custom/plugins/EssmannFaq/" "$PLUGINS/EssmannFaq/"

step "Plugins und Migrationen"
console plugin:refresh --quiet
# Erst den Container neu bauen: plugin:update kompiliert das Theme, und das lief mit dem alten Container
# (neue Konstruktor-Argumente in services.yaml) in "Too few arguments" (Live 04.11.2026, Code war da schon kopiert).
console cache:clear
# Core vor den eigenen Plugins: deren Migrationen und plugin:update bauen auf dem Core-Schema auf (DEPLOYMENT.md, Schritt 7)
migrate_core
# Übergang (mit dem Block "Theme-Wechsel" unten entfernen): Plugin-Konfiguration des Vorgänger-Themes VOR plugin:update
# übernehmen. plugin:update speichert für neue Felder den Standardwert, danach gälte der Schlüssel als gesetzt
# (Stage 17.12.2026: Mindestbestellwert 50 statt 100).
if [ "$THEME" = EssmannTheme ]; then
  console essmann:theme:takeover "$PREVIOUS_THEME" --config-domain="$PREVIOUS_THEME.config" --config-only --apply
fi
# Plugin-Migrationen immer zuerst (der Container kennt nach cache:clear oben alle neuen); plugin:update findet sie
# danach als erledigt vor.
console database:migrate --all Essmann
SHOP_UPDATE=0; THEME_UPDATE=0
if [ -n "$NEW_VERSION" ] && [ "$OLD_VERSION" != "$NEW_VERSION" ]; then SHOP_UPDATE=1; fi
if [ -n "$OLD_THEME_VERSION" ] && [ "$OLD_THEME_VERSION" != "$NEW_THEME_VERSION" ]; then THEME_UPDATE=1; fi
# Opcache VOR plugin:update leeren. plugin:update schreibt die neue Version in die DB, der Cache-Ordner der FPM-Worker
# heißt nach den Plugin-Versionen (var/cache/prod_h<hash>) und wechselt damit. Im leeren neuen Ordner kompiliert FPM
# die neuen Templates, ohne validate_timestamps aber noch mit dem alten Plugin-Bytecode: Live 17.12.2026 22:58:19 bis
# 22:58:28 UTC 500er "Unknown essmann_image_sources filter" (geänderte WebpImageExtension, neues Theme-Template).
# Bis zum Wechsel laufen die Worker komplett auf altem Bytecode, auch Container und Templates (gleiche Pfade). Nach
# den Migrationen ist der Reset erlaubt (DEPLOYMENT.md, Schritt 7). Ohne Versionswechsel bleibt der Cache-Ordner,
# dann reicht der Reset am Ende.
if [ "$SHOP_UPDATE" = 1 ] || [ "$THEME_UPDATE" = 1 ]; then
  echo "  Versionswechsel: Opcache vor plugin:update leeren (Migrationen sind durch)"
  reset_opcache
fi
if [ "$SHOP_UPDATE" = 1 ]; then
  echo "  neue ShopPlugin-Version: plugin:update Essmann"
  console plugin:update Essmann
else
  echo "  gleiche ShopPlugin-Version: kein plugin:update"
fi
if [ "$THEME_UPDATE" = 1 ]; then
  echo "  neue Theme-Version: plugin:update $THEME"
  console plugin:update "$THEME"
fi

# Übergang (nach dem ersten Live-Deploy mit dem Essmann Theme diesen Block entfernen): Vorgänger-Theme übergeben.
# Der Befehl kopiert Theme-Werte und Plugin-Konfiguration und weist die Verkaufskanäle zu; ohne Vorgänger ändert er nichts.
# Bewusst ohne --remove-old: Den alten Theme-Datensatz und die alten Config-Schlüssel löscht auf Live niemand automatisch.
if [ "$THEME" = EssmannTheme ]; then
  step "Theme-Wechsel auf EssmannTheme (einmalig)"
  console plugin:install --activate EssmannTheme
  console essmann:theme:takeover "$PREVIOUS_THEME" --config-domain="$PREVIOUS_THEME.config" --apply
  if [ -d "${PLUGINS:?}/$PREVIOUS_THEME" ]; then
    echo "  entferne alten Theme-Ordner $PREVIOUS_THEME (liegt im Plugin-Backup von eben)"
    rm -rf "${PLUGINS:?}/$PREVIOUS_THEME"
    console plugin:refresh --quiet
  fi
fi

step "Cache, Assets, Theme (Reihenfolge ist Absicht, DEPLOYMENT.md Schritt 7 bis 8a)"
console cache:clear
console assets:install
console theme:compile --active-only
console cache:clear
clear_pools
reset_opcache
clear_pools

if [ "$WITH_CATEGORY_CONTENT" = 1 ]; then
  step "Kategorie-Inhalte und FAQ neu importieren (DEPLOYMENT.md Schritt 9)"
  console essmann:setup:category-content-block
  console essmann:import:category-content --write
  console essmann:import:category-faq --write
  clear_pools
  console cache:clear
  reset_opcache
  clear_pools
fi

mkdir -p "$MARKER_DIR"
printf 'at=%s\nby=%s\nsha=%s\nbranch=%s\nversion=%s\nbackup=%s\n' "$(date '+%Y-%m-%d %H:%M')" "$(whoami)" "$SHA" "$BRANCH" "$NEW_VERSION" "$BACKUP" > "$MARKER_DIR/last-deploy"

step "Smoke-Test"
problems=0
code=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 30 "$URL/")
[ "$code" = 200 ] && echo "  Startseite: 200" || { warn "Startseite antwortet mit $code"; problems=1; }
# Kein "cmd | grep -q" unter pipefail: grep beendet sich frueh, die Pipe bricht (SIGPIPE) und meldet faelschlich "nicht gefunden".
# Der Server ruft seine eigene URL ueber Cloudflare ab und bekommt sporadisch 522/000, deshalb mit Wiederholungen.
fetch() { curl -sk --max-time 30 --retry 3 --retry-delay 2 --retry-all-errors "$@" || true; }
listing=$(fetch "$URL$SMOKE_LISTING_PATH")
if grep -q 'essmann-spec-table' <<<"$listing"; then echo "  Listing: essmann-spec-table vorhanden"; else warn "Listing $SMOKE_LISTING_PATH ohne essmann-spec-table"; problems=1; fi
if [ -n "$SMOKE_PRODUCT_PATH" ]; then
  product=$(fetch "$URL$SMOKE_PRODUCT_PATH")
  blocks=$(grep -o 'application/ld+json' <<<"$product" | wc -l | tr -d ' ')
  [ "$blocks" = 2 ] && echo "  Produktseite: 2 ld+json-Blöcke" || { warn "Produktseite hat $blocks ld+json-Blöcke statt 2 (Opcache? Alt-Plugin?)"; problems=1; }
fi
login=$(fetch "$URL/account/login")
if grep -q 'noindex,nofollow' <<<"$login"; then echo "  /account/login: noindex,nofollow"; else warn "/account/login ohne noindex,nofollow"; problems=1; fi

if [ "$problems" = 1 ]; then
  warn "Smoke-Test mit Befunden. Rückweg: tar xzf $BACKUP -C $ROOT, dann cache:clear, Pools, Opcache."
  exit 2
fi
printf '\n%sLive deployt: %s (ShopPlugin %s). Plugin-Backup: %s%s\n' "$C_OK" "$SHA" "$NEW_VERSION" "$BACKUP" "$C_END"
