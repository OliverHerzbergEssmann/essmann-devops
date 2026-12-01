#!/usr/bin/env bash
#
# Stellt PayPal, Mollie und Amazon Pay auf Stage in den Sandbox-/Testmodus und schaltet danach die Zahlarten ein,
# die auf Live aktiv sind. Läuft AUF Stage, gestartet per `ops shop:payments:sandbox stage` (auch am Ende von
# `ops shop:db:sync stage`), das diese Datei bei jedem Aufruf hochlädt.
#
# Die Reihenfolge ist die Sicherung: erst die Schalter (global und jede Verkaufskanal-Überschreibung), dann die
# Prüfung, nur bei bestandener Prüfung die Zahlarten an. Fällt die Prüfung durch, werden alle drei Anbieter
# deaktiviert, damit nie ein Live-Zugang auf Stage zahlbar ist.
#
# Die Zugänge kommen mit dem Live-Dump: PayPal clientIdSandbox/clientSecretSandbox, Mollie testApiKey,
# Amazon Pay derselbe Schlüssel mit sandbox=true. Für PayPal gilt stattdessen die eigene Sandbox-App aus
# ~/.essmann-ops/paypal-sandbox.env, wenn die Datei auf dem Stage-Server liegt.
#
# Umgebung (setzt ops): ROOT, PHP (als www-data), URL, METHODS (technical_names, durch Leerzeichen getrennt)
set -euo pipefail

ROOT="${ROOT:-/var/www/shopware}"
PHP="${PHP:-sudo -u www-data php}"
URL="${URL:-}"
METHODS="${METHODS:-}"
FLAGS="SwagPayPal.settings.sandbox MolliePayments.config.testMode SwagAmazonPay.settings.sandbox"
# Eigene PayPal-Sandbox-App (optional, nur auf dem Stage-Server, Rechte 600):
#   PAYPAL_SANDBOX_CLIENT_ID=…
#   PAYPAL_SANDBOX_CLIENT_SECRET=…
PAYPAL_SANDBOX_FILE="$HOME/.essmann-ops/paypal-sandbox.env"

if [ -t 1 ]; then C_STEP=$'\033[1;34m'; C_OK=$'\033[1;32m'; C_END=$'\033[0m'; else C_STEP=''; C_OK=''; C_END=''; fi
step() { printf '\n%s==> %s%s\n' "$C_STEP" "$1" "$C_END"; }
note() { printf '    %s\n' "$1"; }
fail() { printf '\n\033[1;31mFEHLER: %s\033[0m\n' "$1" >&2; exit 1; }

case "$URL" in *essmann-shop.com*) fail "Das ist Live ($URL). Sandbox-Zahlarten gibt es nur auf Stage." ;; esac
[ -n "$METHODS" ] || fail "METHODS ist leer: keine Zahlarten von Live bekommen."
for m in $METHODS; do case "$m" in *[!a-z0-9_]*) fail "Unerwarteter technical_name: $m" ;; esac; done
cd "$ROOT"

# Führt PHP-Code von stdin mit Shopware-DB-Verbindung aus; Argumente landen in $argv (sudo reicht keine Umgebung durch)
db_php() {
  # shellcheck disable=SC2086
  $PHP -d display_errors=stderr -- "$@"
}
PHP_HEAD='<?php
error_reporting(E_ALL & ~E_DEPRECATED);
require "vendor/autoload.php";
(new Symfony\Component\Dotenv\Dotenv())->usePutenv()->bootEnv(getcwd() . "/.env");
$db = Shopware\Core\Kernel::getConnection();
$keys = array_slice($argv, 1);'

deactivate_all() {
  db_php <<PHP
$PHP_HEAD
\$n = \$db->executeStatement("UPDATE payment_method SET active = 0 WHERE handler_identifier LIKE '%PayPal%' OR handler_identifier LIKE '%Mollie%' OR handler_identifier LIKE '%Amazon%'");
echo "    \$n Zahlarten deaktiviert\n";
PHP
}

step "Sandbox-/Testmodus setzen (global und je Verkaufskanal-Überschreibung)"
for key in $FLAGS; do
  $PHP bin/console system:config:set "$key" true --json --quiet
  note "$key = true (global)"
  overrides=$(db_php "$key" <<PHP
$PHP_HEAD
echo implode("\n", \$db->fetchFirstColumn("SELECT LOWER(HEX(sales_channel_id)) FROM system_config WHERE configuration_key = ? AND sales_channel_id IS NOT NULL", [\$keys[0]])), "\n";
PHP
  )
  for sc in $(printf '%s\n' "$overrides" | grep -E '^[0-9a-f]{32}$' || true); do
    $PHP bin/console system:config:set "$key" true --json --salesChannelId="$sc" --quiet
    note "$key = true (Verkaufskanal $sc)"
  done
done

step "PayPal-Sandbox-Zugang aus $PAYPAL_SANDBOX_FILE"
# Der Live-Dump bringt die Sandbox-App mit, die damals jemand anderes angelegt hat. Liegt die Datei vor, gilt
# stattdessen die eigene App. Die Werte gehen per stdin in PHP (nicht in die Prozessliste) und werden vor dem
# Schreiben bei PayPal geprüft; ungültige bleiben ungeschrieben, dann gilt weiter der Stand aus dem Dump.
pp_ok=0
if [ -r "$PAYPAL_SANDBOX_FILE" ]; then
  pp_id=$(sed -n 's/^PAYPAL_SANDBOX_CLIENT_ID=//p' "$PAYPAL_SANDBOX_FILE" | tr -d '[:space:]')
  pp_secret=$(sed -n 's/^PAYPAL_SANDBOX_CLIENT_SECRET=//p' "$PAYPAL_SANDBOX_FILE" | tr -d '[:space:]')
  pp_ok=1
  case "$pp_id$pp_secret" in
    *[!A-Za-z0-9_-]*) note "WARNUNG: $PAYPAL_SANDBOX_FILE enthält unerwartete Zeichen, es bleibt die Sandbox-App aus dem Live-Dump"; pp_ok=0 ;;
  esac
  if [ -z "$pp_id" ] || [ -z "$pp_secret" ]; then
    note "WARNUNG: PAYPAL_SANDBOX_CLIENT_ID oder PAYPAL_SANDBOX_CLIENT_SECRET ist leer, es bleibt die Sandbox-App aus dem Live-Dump"
    pp_ok=0
  fi
fi
if [ "$pp_ok" -eq 1 ]; then
  db_php <<PHP
$PHP_HEAD
\$id = "$pp_id"; \$secret = "$pp_secret";
\$c = curl_init("https://api-m.sandbox.paypal.com/v1/oauth2/token");
curl_setopt_array(\$c, [CURLOPT_RETURNTRANSFER => true, CURLOPT_POST => true, CURLOPT_POSTFIELDS => "grant_type=client_credentials", CURLOPT_USERPWD => \$id . ":" . \$secret, CURLOPT_TIMEOUT => 20]);
curl_exec(\$c);
\$code = curl_getinfo(\$c, CURLINFO_HTTP_CODE);
if (\$code !== 200) {
    echo "    WARNUNG: PayPal lehnt den Zugang ab (HTTP \$code), es bleibt die Sandbox-App aus dem Live-Dump\n";
    exit(0);
}
foreach (["SwagPayPal.settings.clientIdSandbox" => \$id, "SwagPayPal.settings.clientSecretSandbox" => \$secret] as \$key => \$value) {
    \$json = json_encode(["_value" => \$value]);
    \$n = \$db->executeStatement("UPDATE system_config SET configuration_value = ?, updated_at = NOW(3) WHERE configuration_key = ? AND sales_channel_id IS NULL", [\$json, \$key]);
    if (\$n === 0) {
        \$db->executeStatement("INSERT INTO system_config (id, configuration_key, configuration_value, sales_channel_id, created_at) VALUES (?, ?, ?, NULL, NOW(3))", [random_bytes(16), \$key, \$json]);
    }
}
// Verkaufskanal-Überschreibungen würden die eigene App verdecken
\$db->executeStatement("DELETE FROM system_config WHERE configuration_key IN ('SwagPayPal.settings.clientIdSandbox', 'SwagPayPal.settings.clientSecretSandbox', 'SwagPayPal.settings.merchantPayerIdSandbox') AND sales_channel_id IS NOT NULL");
echo "    eigene Sandbox-App eingetragen (Client-ID " . substr(\$id, 0, 8) . "…), bei PayPal geprüft\n";
PHP
elif [ ! -r "$PAYPAL_SANDBOX_FILE" ]; then
  note "keine Datei, es bleibt die Sandbox-App aus dem Live-Dump"
fi
unset pp_id pp_secret

step "Prüfen, ob jeder Schalter überall auf true steht"
# shellcheck disable=SC2086
check=$(db_php $FLAGS <<PHP
$PHP_HEAD
\$bad = [];
foreach (\$keys as \$k) {
    \$rows = \$db->fetchAllAssociative("SELECT sales_channel_id IS NULL AS global, configuration_value AS v FROM system_config WHERE configuration_key = ?", [\$k]);
    if (!array_filter(\$rows, fn (\$r) => (int) \$r["global"] === 1)) { \$bad[] = "\$k: kein globaler Wert"; }
    foreach (\$rows as \$r) {
        if ((json_decode((string) \$r["v"], true)["_value"] ?? null) !== true) { \$bad[] = "\$k: " . ((int) \$r["global"] ? "global" : "Verkaufskanal") . " nicht true"; }
    }
}
echo \$bad === [] ? "ok" : implode("; ", \$bad);
PHP
)
if [ "$check" != "ok" ]; then
  deactivate_all
  fail "Sandbox-Prüfung nicht bestanden ($check). PayPal, Mollie und Amazon Pay sind deaktiviert."
fi
note "alle drei Anbieter im Sandbox-/Testmodus"

step "Zahlarten einschalten, die auf Live aktiv sind"
# shellcheck disable=SC2086
db_php $METHODS <<PHP
$PHP_HEAD
\$in = implode(",", array_fill(0, count(\$keys), "?"));
\$db->executeStatement("UPDATE payment_method SET active = 0 WHERE handler_identifier LIKE '%PayPal%' OR handler_identifier LIKE '%Mollie%' OR handler_identifier LIKE '%Amazon%'");
\$db->executeStatement("UPDATE payment_method SET active = 1 WHERE technical_name IN (\$in) AND (handler_identifier LIKE '%PayPal%' OR handler_identifier LIKE '%Mollie%' OR handler_identifier LIKE '%Amazon%')", \$keys);
foreach (\$db->fetchFirstColumn("SELECT technical_name FROM payment_method WHERE active = 1 AND (handler_identifier LIKE '%PayPal%' OR handler_identifier LIKE '%Mollie%' OR handler_identifier LIKE '%Amazon%') ORDER BY technical_name") as \$t) {
    echo "    aktiv: \$t\n";
}
PHP

step "Cache leeren, Theme kompilieren, Opcache leeren"
# theme:compile MUSS nach cache:clear kommen, sonst 503 auf all.css/js (siehe db-sync-stage.sh)
$PHP bin/console cache:clear --quiet
$PHP bin/console cache:pool:clear cache.object cache.http cache.tags --quiet || true
$PHP bin/console theme:compile --active-only --quiet
for _ in $(seq 1 30); do curl -sk -o /dev/null "$URL/clear_cache.php"; done

printf '\n%sStage zahlt jetzt nur gegen Sandboxen: PayPal Sandbox, Mollie Testmodus, Amazon Pay Sandbox.%s\n' "$C_OK" "$C_END"
