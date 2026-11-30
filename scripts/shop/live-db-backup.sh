#!/usr/bin/env bash
#
# Erstellt ein Backup der Live-Datenbank, bevor ein Live-Deploy etwas an Live ändert.
# Der Dump bleibt auf Live (~/backups/ im Home-Verzeichnis, nicht /tmp) liegen. Eine Kopie kommt
# auf den Mac nach LOCAL_DIR.
#
# Umgebungsvariablen:
#   LOCAL_DIR  Zielordner auf dem Mac (Vorgabe var/ im aktuellen Ordner)
#   KEEP       wenn gesetzt: auf dem Mac (LOCAL_DIR) und auf Live (~/backups/) bleiben nur die neuesten
#              KEEP Dumps dieses Skripts, ältere werden gelöscht. Auf Live erst, wenn die Kopie auf dem
#              Mac vollständig ist. `ops` setzt LOCAL_DIR auf den zentralen Sicherungsordner und KEEP auf
#              backup.keep aus config/environments.yaml (3). Ohne KEEP wird nirgends etwas gelöscht.
#
# Der Dump enthält Kundendaten: Ordner und Datei sind nur für den eigenen Benutzer lesbar.
#
# Usage: ./live-db-backup.sh
# Voraussetzung: SSH-Alias "prod" (öffentlich erreichbar, kein VPN nötig, siehe
# .ddev/commands/host/db-pull für dieselbe Credential-Auslese-Technik).

set -euo pipefail
source "$(cd "$(dirname "$0")/.." && pwd)/lib.sh"

SSH_ALIAS="prod"
LOCAL_DIR="${LOCAL_DIR:-var}"
KEEP="${KEEP:-}"

echo "→ Erstelle retiniertes DB-Backup auf Live (kann etwas dauern)..."

REMOTE_PATH=$(ssh "$SSH_ALIAS" 'bash -s' << 'REMOTE_SCRIPT'
set -euo pipefail
trap 'rm -f /tmp/.my_essmann_backup.cnf' EXIT

# PHP liest .env + .env.local, schreibt temp my.cnf mit korrekten Credentials
# (gleiche Technik wie .ddev/commands/host/db-pull)
DB_NAME=$(php -r "
    \$env = [];
    foreach (['.env', '.env.local'] as \$f) {
        \$path = '/var/www/clients/client80/web225/web/' . \$f;
        if (!file_exists(\$path)) continue;
        foreach (file(\$path) as \$line) {
            \$line = trim(\$line);
            if (\$line === '' || \$line[0] === '#' || strpos(\$line, '=') === false) continue;
            [\$k, \$v] = explode('=', \$line, 2);
            \$env[trim(\$k)] = trim(\$v, chr(34) . chr(39));
        }
    }
    if (empty(\$env['DATABASE_URL'])) { fwrite(STDERR, 'DATABASE_URL nicht gefunden.' . PHP_EOL); exit(1); }
    \$url = parse_url(\$env['DATABASE_URL']);
    \$cnf  = '[client]' . PHP_EOL;
    \$cnf .= 'user='     . \$url['user'] . PHP_EOL;
    \$cnf .= 'password=' . urldecode(\$url['pass']) . PHP_EOL;
    \$cnf .= 'host='     . \$url['host'] . PHP_EOL;
    \$cnf .= 'port='     . (\$url['port'] ?? 3306) . PHP_EOL;
    file_put_contents('/tmp/.my_essmann_backup.cnf', \$cnf);
    echo ltrim(\$url['path'], '/');
")

mkdir -p ~/backups
TIMESTAMP=$(date +%Y%m%d-%H%M%S)
BACKUP_FILE=~/backups/essmann-live-backup-${TIMESTAMP}.sql.gz

mysqldump \
    --defaults-file=/tmp/.my_essmann_backup.cnf \
    --single-transaction \
    --quick \
    --no-tablespaces \
    "$DB_NAME" | gzip > "$BACKUP_FILE"

# Absoluter Pfad fürs scp auf dem Mac
readlink -f "$BACKUP_FILE"
REMOTE_SCRIPT
)

echo "→ Backup auf Live: $REMOTE_PATH"

# Prüfen ob Dump plausibel groß ist — verhindert ein stilles, leeres/kaputtes Backup
ACTUAL_SIZE=$(ssh "$SSH_ALIAS" "stat -c%s '$REMOTE_PATH'")
MIN_SIZE=10000

if [ "$ACTUAL_SIZE" -lt "$MIN_SIZE" ]; then
    echo "Fehler: Backup ist verdächtig klein (${ACTUAL_SIZE} Bytes) – möglicherweise fehlgeschlagen."
    exit 1
fi

echo "→ Ziehe Kopie auf den Mac ($(( ACTUAL_SIZE / 1024 / 1024 )) MB)..."
mkdir -p "$LOCAL_DIR"
LOCAL_DIR="$(cd "$LOCAL_DIR" && pwd)"
LOCAL_FILE="$LOCAL_DIR/$(basename "$REMOTE_PATH")"
scp "$SSH_ALIAS:$REMOTE_PATH" "$LOCAL_DIR/"
chmod 600 "$LOCAL_FILE"

LOCAL_SIZE=$(stat -f%z "$LOCAL_FILE" 2>/dev/null || stat -c%s "$LOCAL_FILE")
if [ "$LOCAL_SIZE" != "$ACTUAL_SIZE" ]; then
    echo "Fehler: Kopie auf dem Mac ist unvollständig (${LOCAL_SIZE} statt ${ACTUAL_SIZE} Bytes)."
    exit 1
fi

if [ -n "$KEEP" ]; then
    chmod 700 "$LOCAL_DIR"
    echo "→ Aufräumen auf dem Mac: die neuesten $KEEP Dumps bleiben in $LOCAL_DIR"
    keep_latest "$LOCAL_DIR" "$KEEP" 'essmann-live-backup-[0-9]{8}-[0-9]{6}\.sql\.gz'

    # Auf Live ebenso, erst jetzt: Der neue Dump liegt vollständig auf dem Mac. Sonst lief ~/backups/ voll
    # (Olli, 30.11.2026: drei reichen). Gleiche Regel wie keep_latest, lib.sh gibt es auf Live nicht.
    echo "→ Aufräumen auf Live: die neuesten $KEEP Dumps bleiben in ~/backups/"
    # Scheitert das Aufräumen, ist das Backup trotzdem da: nur warnen, den Deploy nicht abbrechen.
    ssh "$SSH_ALIAS" "KEEP=$KEEP bash -s" << 'REMOTE_PRUNE' || echo "WARNUNG: Aufräumen auf Live fehlgeschlagen, das neue Backup ist trotzdem vollständig." >&2
set -euo pipefail
case "$KEEP" in ''|*[!0-9]*|0) echo "KEEP muss eine Zahl ab 1 sein, war '$KEEP'." >&2; exit 1 ;; esac
cd ~/backups
ls -1 | { grep -E '^essmann-live-backup-[0-9]{8}-[0-9]{6}\.sql\.gz$' || true; } | LC_ALL=C sort | head -n -"$KEEP" | while IFS= read -r name; do
    echo "  lösche alte Sicherung auf Live: $name"
    rm -f -- "$name"
done
REMOTE_PRUNE
fi

echo ""
echo "Fertig. Backup liegt an zwei Orten:"
echo "  - Live: $REMOTE_PATH"
echo "  - Mac:  $LOCAL_FILE"
echo ""
echo "Restore im Notfall (auf Live, per ssh $SSH_ALIAS):"
echo "  gunzip -c $REMOTE_PATH | mysql --defaults-file=<credentials-siehe-oben> <db_name>"
