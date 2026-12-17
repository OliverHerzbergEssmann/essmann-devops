#!/usr/bin/env bash
#
# DB-Sync Live -> Stage. Läuft AUF dem Stage-Server (herzberg), gestartet per `ops shop:db:sync stage`,
# das diese Datei bei jedem Aufruf hochlädt. Nichts mehr nach /usr/local/bin kopieren.
#
# Standardmäßig ohne Kunden-/Bestell-/Anfragedaten; --with-customer-data übernimmt alles (Support-Fälle).
# PayPal/Mollie/Amazon Pay werden deaktiviert; danach schaltet `ops shop:payments:sandbox stage` sie im Sandbox-/Testmodus ein.
# Danach gilt immer: Captcha aus, URLs umgeschrieben, admin/shopware vorhanden, kein Tracking, Mailer auf Mailpit.
# Die API-Integrationen von Stage (PIM, ESSY usw.) behalten ihre Schlüssel.
#
# Voraussetzung: SSH-Agent-Forwarding (Stage -> Live läuft mit dem Mac-Key).
#
MARKER_DIR="${MARKER_DIR:-$HOME/.essmann-ops/shop}"
set -e
trap 'rm -f "$DUMP_FILE" "$CLEAN_FILE" "$INTEGRATION_BACKUP"' EXIT

WITH_CUSTOMER_DATA=0
for arg in "$@"; do
    case "$arg" in
        --with-customer-data)
            WITH_CUSTOMER_DATA=1
            ;;
        *)
            echo "Unbekannter Parameter: $arg" >&2
            echo "Usage: db-sync [--with-customer-data]" >&2
            exit 1
            ;;
    esac
done

PROD_HOST="s8.weblabels-server.de"
PROD_USER="hw_waegetech_essmann_ssh"
PROD_SHOPWARE="/var/www/clients/client80/web225/web"
STAGE_SHOPWARE="/var/www/shopware"
PROD_URL="https://www.essmann-shop.com"
STAGE_URL="http://essmann-shop.essmann.intern"
DUMP_FILE="/tmp/prod_dump_$(date +%Y%m%d_%H%M%S).sql"
CLEAN_FILE="${DUMP_FILE%.sql}_clean.sql"
INTEGRATION_BACKUP="${DUMP_FILE%.sql}_integrations.sql"

echo "--- DB-Sync von Prod -> Stage ---"

# Muss vor dem DB-Import laufen: sonst kann der Container an Plugin-Klassen scheitern, die die
# frisch importierte Live-DB referenziert, es auf Stage aber noch nicht gibt. EssmannTheme/ShopPlugin/
# EssmannFaq sind versioniert und bleiben bewusst auf main-Stand, nicht auf Live-Stand (analog zu
# .ddev/commands/host/db-pull).
echo "[1/18] Fremd-Plugin-Dateien von Prod spiegeln (nicht versioniert, sonst driften sie auseinander)..."
# --no-perms --no-times: Fremd-Plugin-Ordner gehoeren www-data, db-sync laeuft aber als
# herzberg ohne sudo -> Inhalte lassen sich schreiben, aber utime/chmod auf fremden Dateien
# scheitert mit "Operation not permitted" und bricht das ganze Script per set -e ab (Fund
# 2026-08-03). Zeitstempel/Rechte sind hier ohnehin irrelevant, nur der Inhalt zaehlt.
rsync -a --no-perms --no-times --delete \
  --exclude=EssmannTheme --exclude=WebLabels --exclude=ShopPlugin --exclude=EssmannFaq \
  --exclude=.DS_Store --exclude=.gitignore --exclude=.gitkeep \
  --exclude=webla_zusatzoptionen.zip \
  -e ssh \
  "$PROD_USER@$PROD_HOST:$PROD_SHOPWARE/custom/plugins/" \
  "$STAGE_SHOPWARE/custom/plugins/"

echo "[2/18] Stage Credentials laden..."
STAGE_DB_URL=$(grep DATABASE_URL $STAGE_SHOPWARE/.env.local | cut -d'=' -f2- | tr -d '"')
STAGE_DB_USER=$(echo "$STAGE_DB_URL" | sed 's|mysql://||' | cut -d':' -f1)
STAGE_DB_PASS=$(echo "$STAGE_DB_URL" | sed 's|mysql://[^:]*:||' | cut -d'@' -f1)
STAGE_DB_HOST=$(echo "$STAGE_DB_URL" | cut -d'@' -f2 | cut -d':' -f1)
STAGE_DB_NAME=$(echo "$STAGE_DB_URL" | cut -d'/' -f4 | cut -d'?' -f1)

echo "[3/18] Dump von Prod ziehen (komprimiert)..."
ssh "$PROD_USER@$PROD_HOST" bash << 'ENDSSH' | gzip -d > "$DUMP_FILE"
DB_URL=$(grep DATABASE_URL /var/www/clients/client80/web225/web/.env.local | cut -d'=' -f2- | tr -d '"')
DB_USER=$(echo "$DB_URL" | sed 's|mysql://||' | cut -d':' -f1)
DB_PASS=$(echo "$DB_URL" | sed 's|mysql://[^:]*:||' | cut -d'@' -f1)
DB_HOST=$(echo "$DB_URL" | cut -d'@' -f2 | cut -d':' -f1)
DB_NAME=$(echo "$DB_URL" | cut -d'/' -f4 | cut -d'?' -f1)

printf "[client]\nhost=%s\nuser=%s\npassword=%s\n" "$DB_HOST" "$DB_USER" "$DB_PASS" > /tmp/.my_sync.cnf

mysqldump --defaults-file=/tmp/.my_sync.cnf \
  --single-transaction --quick --lock-tables=false \
  $DB_NAME | gzip

rm /tmp/.my_sync.cnf
ENDSSH

echo "[3/18] Dump-Groesse: $(du -sh $DUMP_FILE | cut -f1)"

echo "[4/18] Dump bereinigen..."
sed \
  -e 's/^ALTER DATABASE.*//' \
  -e 's/\/\*!50017 DEFINER=`[^`]*`@`[^`]*`\*\/ //' \
  "$DUMP_FILE" > "$CLEAN_FILE"

echo "[5/18] API-Integrationen von Stage sichern (PIM, ESSY usw., sonst gelten danach die Schluessel von Live und jede Anbindung muss neu eingerichtet werden)..."
# App-Integrationen (DooFinder, Swag*) gehoeren zur App-Registrierung und kommen weiter von Live. acl_role nur ergaenzen
# (INSERT IGNORE): ein REPLACE loeschte per CASCADE die Rollen-Zuordnungen der Benutzer, app.acl_role_id ist RESTRICT.
APP_INTEGRATIONS="SELECT integration_id FROM app WHERE integration_id IS NOT NULL"
INTEGRATION_DUMP_OPTS=(--no-create-info --skip-triggers --compact --complete-insert --skip-lock-tables)
(
  umask 077
  {
    mysqldump -h "$STAGE_DB_HOST" -u "$STAGE_DB_USER" -p"$STAGE_DB_PASS" "$STAGE_DB_NAME" "${INTEGRATION_DUMP_OPTS[@]}" --insert-ignore \
      --where="id IN (SELECT acl_role_id FROM integration_role WHERE integration_id NOT IN ($APP_INTEGRATIONS))" acl_role
    mysqldump -h "$STAGE_DB_HOST" -u "$STAGE_DB_USER" -p"$STAGE_DB_PASS" "$STAGE_DB_NAME" "${INTEGRATION_DUMP_OPTS[@]}" --replace \
      --where="id NOT IN ($APP_INTEGRATIONS)" integration
    mysqldump -h "$STAGE_DB_HOST" -u "$STAGE_DB_USER" -p"$STAGE_DB_PASS" "$STAGE_DB_NAME" "${INTEGRATION_DUMP_OPTS[@]}" --insert-ignore \
      --where="integration_id NOT IN ($APP_INTEGRATIONS)" integration_role
  } > "$INTEGRATION_BACKUP" 2>/dev/null
) || {
  echo "  WARNUNG: Sicherung fehlgeschlagen, nach dem Import gelten die Integrationen von Live."
  : > "$INTEGRATION_BACKUP"
}

echo "[6/18] Stage DB leeren und importieren..."
mysql -h "$STAGE_DB_HOST" -u "$STAGE_DB_USER" -p"$STAGE_DB_PASS" \
  -e "DROP DATABASE IF EXISTS $STAGE_DB_NAME; CREATE DATABASE $STAGE_DB_NAME CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;"

mysql -h "$STAGE_DB_HOST" -u "$STAGE_DB_USER" -p"$STAGE_DB_PASS" \
  "$STAGE_DB_NAME" < "$CLEAN_FILE"

echo "[7/18] URLs anpassen..."
mysql -h "$STAGE_DB_HOST" -u "$STAGE_DB_USER" -p"$STAGE_DB_PASS" "$STAGE_DB_NAME" << SQLEOF
UPDATE sales_channel_domain SET url = REPLACE(url, '$PROD_URL', '$STAGE_URL');
UPDATE system_config SET configuration_value = REPLACE(configuration_value, '$PROD_URL', '$STAGE_URL')
  WHERE configuration_key LIKE '%domain%' OR configuration_key LIKE '%url%' OR configuration_key LIKE '%host%';
UPDATE seo_url SET is_modified = 0;
SQLEOF

echo "[8/18] PayPal/Mollie/Amazon Pay deaktivieren (Live-Zugänge; die Sandbox schaltet danach shop:payments:sandbox ein)..."
mysql -h "$STAGE_DB_HOST" -u "$STAGE_DB_USER" -p"$STAGE_DB_PASS" "$STAGE_DB_NAME" \
  -e "UPDATE payment_method SET active = 0 WHERE handler_identifier LIKE '%PayPal%' OR handler_identifier LIKE '%Mollie%' OR handler_identifier LIKE '%Amazon%';"
# Live-PayPal-Zugänge und Webhook-ID raus, Sandbox an: sonst biegt SwagPayPal bei einem Plugin-Update
# (Update-Lifecycle ruft registerWebhook) den Live-Webhook auf diese Umgebung um (so am 10.12.2026 durch ddev passiert)
mysql -h "$STAGE_DB_HOST" -u "$STAGE_DB_USER" -p"$STAGE_DB_PASS" "$STAGE_DB_NAME" << 'SQLEOF'
DELETE FROM system_config WHERE configuration_key IN ('SwagPayPal.settings.clientId', 'SwagPayPal.settings.clientSecret',
  'SwagPayPal.settings.merchantPayerId', 'SwagPayPal.settings.webhookId', 'SwagPayPal.settings.webhookExecuteToken');
UPDATE system_config SET configuration_value = '{"_value":true}' WHERE configuration_key = 'SwagPayPal.settings.sandbox';
SQLEOF

echo "[9/18] Migrationen ausfuehren..."
cd $STAGE_SHOPWARE
sudo -u www-data php bin/console database:migrate core --all --quiet
sudo -u www-data php bin/console database:migrate Essmann --all --quiet

# Übergang, bis Live auf dem Essmann Theme läuft (danach samt --exclude=WebLabels oben entfernen): Die Live-DB kennt
# noch das Vorgänger-Theme, der Code auf Stage nicht mehr. Ohne Vorgänger in der DB ändert der Befehl nichts.
# Nur wenn der Code hier das neue Theme schon hat, sonst bleibt das Vorgänger-Theme wie importiert.
if [ -f "$STAGE_SHOPWARE/custom/plugins/EssmannTheme/composer.json" ]; then
  echo "       Theme-Wechsel auf EssmannTheme nachziehen..."
  sudo -u www-data php bin/console plugin:refresh --quiet
  sudo -u www-data php bin/console plugin:install --activate EssmannTheme --quiet
  sudo -u www-data php bin/console essmann:theme:takeover WebLabels --config-domain=WebLabels.config --apply --remove-old
fi

# Schutz zuerst: Captcha, Mailer, Tracking und Admin-Login laufen vor dem Loeschen, damit ein Abbruch dort
# nie den Live-SMTP stehen laesst.
echo "[10/18] reCAPTCHA deaktivieren..."
CAPTCHA_JSON='{"_value":{"honeypot":{"name":"Honeypot","isActive":true},"basicCaptcha":{"name":"basicCaptcha","isActive":false},"googleReCaptchaV2":{"name":"googleReCaptchaV2","isActive":false,"config":{"siteKey":"","secretKey":"","invisible":false}},"googleReCaptchaV3":{"name":"googleReCaptchaV3","isActive":false,"config":{"siteKey":"","secretKey":"","thresholdScore":0.5}},"friendlyCaptcha":{"name":"friendlyCaptcha","isActive":false,"config":{"siteKey":"","secretKey":""}}}}'
mysql -h "$STAGE_DB_HOST" -u "$STAGE_DB_USER" -p"$STAGE_DB_PASS" "$STAGE_DB_NAME" \
  -e "UPDATE system_config SET configuration_value = '$CAPTCHA_JSON' WHERE configuration_key = 'core.basicInformation.activeCaptchasV2';"

echo "[11/18] Mailer auf lokales Mailpit umbiegen (sonst gehen Test-Mails ueber den echten Live-SMTP raus)..."
cd $STAGE_SHOPWARE
# Shopware liest die Einzelschluessel (core.mailerSettings.host usw.); ein JSON-Objekt unter
# core.mailerSettings legt nur einen weiteren Schluessel an und laesst den Live-SMTP samt Passwort stehen.
sudo -u www-data php bin/console system:config:set core.mailerSettings.emailAgent smtp --quiet
sudo -u www-data php bin/console system:config:set core.mailerSettings.host 127.0.0.1 --quiet
sudo -u www-data php bin/console system:config:set core.mailerSettings.port 1025 --json --quiet
sudo -u www-data php bin/console system:config:set core.mailerSettings.username '' --quiet
sudo -u www-data php bin/console system:config:set core.mailerSettings.password '' --quiet
sudo -u www-data php bin/console system:config:set core.mailerSettings.encryption '' --quiet
sudo -u www-data php bin/console system:config:set core.mailerSettings.disableDelivery false --json --quiet

echo "[12/18] Tracking-Tools, Crisp-Chat und DooFinder-App deaktivieren (Google Analytics/Ads/Tag Manager; Crisp und DooFinder nur auf Live)..."
sudo -u www-data php bin/console plugin:deactivate DIScoGA4 --quiet || true
# Crisp-Chat: Website-ID leeren, sonst landen Besucher und Test-Chats von Stage im Live-Postfach (leer = Theme rendert nichts)
sudo -u www-data php bin/console system:config:set Essmann.config.crispWebsiteId --json "null" --quiet
# Stage hat die Live-Registrierung der App: aktiv schickt sie Webhooks (product.written, sales_channel.written) an DooFinder
# und zeigt den Such-Layer des Live-Accounts. Der ShopPlugin-Schutz (LiveEnvironment) sperrt das zusaetzlich im Code.
sudo -u www-data php bin/console app:deactivate DooFinder --quiet || true

echo "[13/18] Admin-Login anlegen (admin/shopware) falls noch nicht vorhanden..."
if ! mysql -h "$STAGE_DB_HOST" -u "$STAGE_DB_USER" -p"$STAGE_DB_PASS" "$STAGE_DB_NAME" -se "SELECT 1 FROM user WHERE username = 'admin'" | grep -q 1; then
  sudo -u www-data php bin/console user:create admin --password=shopware --admin --no-interaction --quiet
  mysql -h "$STAGE_DB_HOST" -u "$STAGE_DB_USER" -p"$STAGE_DB_PASS" "$STAGE_DB_NAME" \
    -e "UPDATE user u JOIN locale l ON l.code = 'de-DE' SET u.locale_id = l.id WHERE u.username = 'admin';"
fi

# Nach den Schutzschritten: scheitert das Zurueckspielen, steht nur die Integration falsch, nie der Live-SMTP.
# REPLACE auf integration loescht per CASCADE die Rollen-Zuordnung derselben ID, die Sicherung bringt sie danach zurueck.
echo "[14/18] API-Integrationen von Stage zurueckspielen (Schluessel wie vor dem Import; eine Live-Integration mit derselben ID wird ersetzt)..."
if [ -s "$INTEGRATION_BACKUP" ]; then
  mysql -h "$STAGE_DB_HOST" -u "$STAGE_DB_USER" -p"$STAGE_DB_PASS" "$STAGE_DB_NAME" < "$INTEGRATION_BACKUP" \
    || echo "  WARNUNG: Zurueckspielen fehlgeschlagen, es gelten die Integrationen von Live (PIM/ESSY dann neu einrichten)."
else
  echo "  Nichts gesichert, es gelten die Integrationen von Live."
fi

if [ "$WITH_CUSTOMER_DATA" -eq 0 ]; then
  echo "[15/18] Kundendaten entfernen (Anfragen, Bestellungen, Kunden, Newsletter-Abonnenten, Gast-Bewertungen, Mail-Archiv – mit --with-customer-data z.B. fuer Support-Faelle uebernehmen)..."
  # Alles in einer Transaktion: mysql bricht beim ersten Fehler ab, dann wird zurueckgerollt und es bleibt nichts halb geloescht
  mysql -h "$STAGE_DB_HOST" -u "$STAGE_DB_USER" -p"$STAGE_DB_PASS" "$STAGE_DB_NAME" << 'SQLEOF'
START TRANSACTION;

-- Angebots- und Mietanfragen (Entity seit 07.10.2026, Kinder zuerst); periodrequestform gibt es im Live-System nicht mehr
DELETE FROM essmann_quote_request_rental;
DELETE FROM essmann_quote_request_item;
DELETE FROM essmann_quote_request;
DELETE FROM essmann_bestprice_request;

-- Kontaktanfragen (Einsendungen des Kontaktformulars fuer ESSY, Entity seit 18.11.2026). Die Tabelle legt erst die
-- Migration des ShopPlugins an: fehlt sie (Live-Dump und Code-Stand noch ohne sie), gibt es nichts zu loeschen, und der
-- Block darf daran nicht scheitern. Sobald die Tabelle auf Live liegt, reicht ein schlichtes DELETE.
SET @contact_request_delete = IF(
    (SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = DATABASE() AND table_name = 'essmann_contact_request') > 0,
    'DELETE FROM essmann_contact_request',
    'DO 0'
);
PREPARE contact_request_delete FROM @contact_request_delete;
EXECUTE contact_request_delete;
DEALLOCATE PREPARE contact_request_delete;

DELETE FROM newsletter_recipient;

-- Gast-Bewertungen (kein customer_id) tragen ihre PII direkt in der Zeile (external_user/external_email);
-- Bewertungen mit customer_id werden weiter unten uebers Kunden-Delete anonymisiert (customer_id -> NULL)
DELETE FROM product_review WHERE customer_id IS NULL;

-- document.referenced_document_id ist ein Self-FK (Storno-Beleg -> Original-Rechnung); erst entkoppeln, sonst RESTRICT
UPDATE document SET referenced_document_id = NULL;
DELETE FROM document;

-- quote.customer_id ist RESTRICT (nicht CASCADE) -> muss vor customer geloescht werden
DELETE FROM quote;

-- b2b_components_pending_order.customer_id ist RESTRICT -> muss vor customer geloescht werden
DELETE FROM b2b_components_pending_order;

DELETE FROM `order`;
DELETE FROM customer;

-- Preisanfragen (Fremd-Plugin Nimbits, Name/Mail/Firma/Telefon/Adresse), Kinder zuerst
DELETE FROM nimbits_pricerequests_baskets;
DELETE FROM nimbits_pricerequests;

-- USt-ID-Pruefprotokolle: Request/Response (VIES) enthalten Firmenname und -adresse
DELETE FROM acris_tax_vat_id_validation_log;
DELETE FROM lenz_platform_vat_id_validation_result;
DELETE FROM essmann_vat_id_check;

-- Logs/Queues mit serialisierten Payloads und Kontext (Webhook-Nachrichten, Log-Kontext, Export-Dateien)
DELETE FROM swag_sequence_webhook_event_log;
DELETE FROM webhook_event_log;
DELETE FROM log_entry;
DELETE FROM messenger_messages;
DELETE FROM dead_message;
UPDATE import_export_log SET invalid_records_log_id = NULL;
DELETE FROM import_export_log;
DELETE FROM import_export_file;

-- Kundenbezug in Rest-Tabellen (Kunden sind oben geloescht)
DELETE FROM payment_token;
DELETE FROM swpa_customer_login;
UPDATE wl_search_log SET customer_id = NULL WHERE customer_id IS NOT NULL;

COMMIT;
SQLEOF
else
  echo "[15/18] Kundendaten bleiben erhalten (--with-customer-data)..."
fi

echo "[16/18] Elasticsearch-Index neu aufbauen..."
# Ohne diesen Schritt liest die Storefront nach dem Sync weiter den alten Index: Listing-Filter
# fehlen oder zeigen alte Werte, obwohl die DB stimmt (Fund 11.11.2026: Filter "Kalibrierung"
# fehlte auf Stage, DB identisch mit ddev). db-pull-ddev.sh macht das schon. --no-queue indexiert
# synchron und setzt am Ende den Alias; die Queue ist in Schritt 15 ohnehin geleert worden.
cd $STAGE_SHOPWARE
sudo -u www-data php bin/console es:index --no-queue --no-progress

echo "[17/18] Cache leeren (inkl. Redis-backed Pools), Theme kompilieren, Opcache leeren..."
# WICHTIG: theme:compile MUSS der letzte Schritt sein. Es legt einen Seed im
# Redis-Cache ab, aus dem der Storefront-Request den Theme-Pfad-Hash berechnet.
# Ein cache:clear DANACH loescht den Seed -> die Seite fordert einen nie
# kompilierten Hash an -> 503 auf all.css/js. Daher: erst clear, dann compile.
cd $STAGE_SHOPWARE
sudo -u www-data php bin/console cache:clear
sudo -u www-data php bin/console cache:pool:clear cache.object cache.http cache.tags || true
sudo -u www-data php bin/console theme:compile --active-only
# cache:clear erreicht den PHP-FPM-Opcache nicht; clear_cache.php trifft je Aufruf nur einen Worker, daher 30 Aufrufe
for _ in $(seq 1 30); do curl -sk -o /dev/null "$STAGE_URL/clear_cache.php"; done

echo "[18/18] Dumps aufraumen..."
rm "$DUMP_FILE" "$CLEAN_FILE"

echo ""
echo "DONE: DB-Sync fertig!"
CUSTOMER_DATA_NOTE="Ohne Kunden-/Bestell-/Anfragedaten."
[ "$WITH_CUSTOMER_DATA" -eq 1 ] && CUSTOMER_DATA_NOTE="Inkl. Kunden-/Bestell-/Anfragedaten (--with-customer-data)."
PAYMENT_METHODS_NOTE="PayPal, Mollie und Amazon Pay wurden deaktiviert (ops schaltet sie danach im Sandbox-Modus ein)."
echo "HINWEIS: $CUSTOMER_DATA_NOTE $PAYMENT_METHODS_NOTE Google Analytics/Ads/Tag Manager und Crisp-Chat sind aus. Mailer zeigt auf Mailpit (Port 8025)."

mkdir -p "$MARKER_DIR"
printf 'at=%s\nby=%s\nsource=live\ncustomer_data=%s\n' "$(date '+%Y-%m-%d %H:%M')" "$(whoami)" "$WITH_CUSTOMER_DATA" > "$MARKER_DIR/last-sync"
