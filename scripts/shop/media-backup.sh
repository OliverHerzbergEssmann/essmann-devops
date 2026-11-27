#!/usr/bin/env bash
#
# Sichert die Bilder des Live-Shops auf den Mac: public/media (Originale, auch PDFs) und public/thumbnail.
# Läuft auf dem Mac, liest auf Live nur (rsync über den SSH-Alias), ändert dort nichts.
#
# Jede Sicherung ist ein eigener, vollständiger Ordner <BACKUP_DIR>/<JJJJMMTT-HHMMSS>/{media,thumbnail}.
# Dateien, die sich seit der letzten Sicherung nicht geändert haben, werden nicht noch einmal geladen und nicht
# noch einmal gespeichert, sondern als Hardlink auf die vorige Sicherung gelegt (rsync --link-dest). Drei
# Sicherungen brauchen deshalb etwa so viel Platz wie eine plus die Änderungen dazwischen. Jede bleibt für sich
# vollständig, auch wenn eine ältere gelöscht wird.
#
# Ein abgebrochener Lauf lässt <BACKUP_DIR>/.partial stehen. Der nächste Lauf macht dort weiter und lädt nur,
# was noch fehlt. Erst ein vollständiger Lauf bekommt seinen Zeitstempel-Namen und zählt als Sicherung; danach
# bleiben die neuesten KEEP Sicherungen, ältere werden gelöscht.
#
# Nicht enthalten: files/ (private Dateien wie Rechnungs-PDFs) und die Datenbank.
#
# Umgebungsvariablen:
#   BACKUP_DIR   Zielordner auf dem Mac (absolut), Pflicht
#   SSH_ALIAS    SSH-Alias des Live-Servers (Vorgabe prod)
#   REMOTE_ROOT  Shopware-Wurzel auf Live
#   DIRS         Ordner unter public/, die gesichert werden (Vorgabe "media thumbnail")
#   KEEP         so viele Sicherungen bleiben stehen (Vorgabe 3)
#   DRY_RUN      1 = nur zeigen, was geladen und was gelöscht würde
#   MAX_TRIES    so oft wird rsync bei einem Verbindungsabbruch neu gestartet (Vorgabe 5)

set -euo pipefail
source "$(cd "$(dirname "$0")/.." && pwd)/lib.sh"

SSH_ALIAS="${SSH_ALIAS:-prod}"
REMOTE_ROOT="${REMOTE_ROOT:-/var/www/clients/client80/web225/web}"
BACKUP_DIR="${BACKUP_DIR:?BACKUP_DIR fehlt (Zielordner auf dem Mac)}"
DIRS="${DIRS:-media thumbnail}"
KEEP="${KEEP:-3}"
DRY_RUN="${DRY_RUN:-0}"
MAX_TRIES="${MAX_TRIES:-5}"
STAMP_PATTERN='[0-9]{8}-[0-9]{6}'
# Reserve über die Größe auf Live hinaus, damit die Platte nach der ersten Vollsicherung nicht voll ist
MARGIN_KB=$(( 5 * 1024 * 1024 ))

case "$BACKUP_DIR" in /*) ;; *) fail "BACKUP_DIR muss ein absoluter Pfad sein, war '$BACKUP_DIR'." ;; esac
case "$KEEP" in ''|*[!0-9]*) fail "KEEP muss eine ganze Zahl sein, war '$KEEP'." ;; esac
[ "$KEEP" -ge 1 ] || fail "KEEP muss mindestens 1 sein."

human() { awk -v kb="$1" 'BEGIN { if (kb >= 1048576) printf "%.1f GB", kb / 1048576; else printf "%.0f MB", kb / 1024 }'; }

mkdir -p "$BACKUP_DIR"
PARTIAL="$BACKUP_DIR/.partial"
LATEST="$(ls -1 "$BACKUP_DIR" | grep -E "^${STAMP_PATTERN}\$" | LC_ALL=C sort | tail -n 1 || true)"

step "Bilder auf Live (${SSH_ALIAS}, nur lesend)"
REMOTE_KB=0
REMOTE_FILES=0
for dir in $DIRS; do
  # Eine Zeile "<kB> <Dateien>"; der Ordner muss existieren, sonst wäre die Sicherung unvollständig
  line="$(ssh -o BatchMode=yes "$SSH_ALIAS" "cd '$REMOTE_ROOT/public' && [ -d '$dir' ] && printf '%s %s\n' \"\$(du -sk '$dir' | cut -f1)\" \"\$(find '$dir' -type f | wc -l)\"")" \
    || fail "public/$dir auf Live nicht lesbar."
  kb="${line%% *}"; files="${line##* }"
  note "public/$dir: $files Dateien, $(human "$kb")"
  REMOTE_KB=$(( REMOTE_KB + kb ))
  REMOTE_FILES=$(( REMOTE_FILES + files ))
done

FREE_KB="$(df -k "$BACKUP_DIR" | awk 'NR==2 { print $4 }')"
step "Ziel auf dem Mac: $BACKUP_DIR"
note "frei: $(human "$FREE_KB"), zu sichern: $REMOTE_FILES Dateien, $(human "$REMOTE_KB")"
if [ -n "$LATEST" ]; then
  note "vorige Sicherung: $LATEST (Unverändertes wird von dort verlinkt, nicht neu geladen)"
elif [ -d "$PARTIAL" ]; then
  note "setzt den abgebrochenen Lauf in .partial fort"
else
  note "erste Sicherung: alles wird geladen"
  if [ "$DRY_RUN" != "1" ] && [ "$FREE_KB" -lt $(( REMOTE_KB + MARGIN_KB )) ]; then
    fail "Zu wenig Platz: gebraucht $(human $(( REMOTE_KB + MARGIN_KB ))) (mit Reserve), frei $(human "$FREE_KB")."
  fi
fi

RSYNC_OPTS=(-rlt)
[ -n "$LATEST" ] && RSYNC_OPTS+=("--link-dest=$BACKUP_DIR/$LATEST")

for dir in $DIRS; do
  if [ "$DRY_RUN" = "1" ]; then
    step "Trockenlauf public/$dir (lädt nichts)"
    # Das rsync von macOS (openrsync) nennt im Trockenlauf keine Zahlen, und mit --link-dest bricht seine
    # Liste ab, sobald auf Live eine Datei fehlt, die es in der vorigen Sicherung gibt. Deshalb ohne
    # --link-dest gegen die vorige Sicherung (bzw. den abgebrochenen Lauf) vergleichen und die Zeilen zählen:
    # das sind genau die Dateien, die ein echter Lauf laden würde. -n schreibt nichts.
    compare="$PARTIAL"
    [ -n "$LATEST" ] && [ ! -d "$PARTIAL" ] && compare="$BACKUP_DIR/$LATEST"
    count="$(rsync -n -v -rlt "$SSH_ALIAS:$REMOTE_ROOT/public/$dir" "$compare/" 2>/dev/null | grep -E "^$dir/" | grep -v -c '/$')" || true
    note "würde laden: ${count:-0} Dateien"
    continue
  fi

  step "Lade public/$dir"
  # Eine Übertragung von über 20 GB reißt gelegentlich ab (der Live-Server trennt Verbindungen). rsync setzt
  # dort fort, wo es war: bei Verbindungsfehlern wird bis zu MAX_TRIES-mal neu gestartet, danach bricht das Skript ab.
  rc=0
  for try in $(seq 1 "$MAX_TRIES"); do
    rc=0
    rsync "${RSYNC_OPTS[@]}" --stats -e "ssh -o BatchMode=yes -o ServerAliveInterval=30 -o ServerAliveCountMax=6" \
      "$SSH_ALIAS:$REMOTE_ROOT/public/$dir" "$PARTIAL/" \
      | grep -E 'Number of files|Total file size|Total transferred file size' || rc=${PIPESTATUS[0]}
    # 10, 12, 30, 35, 255 = Verbindung weg oder Zeitüberschreitung: noch einmal versuchen
    case "$rc" in
      10|12|30|35|255) warn "Verbindung zu $SSH_ALIAS abgebrochen (Code $rc), Versuch $try von $MAX_TRIES. Setze fort ..."; sleep 10 ;;
      *) break ;;
    esac
  done
  # 24 = Dateien sind während des Laufs auf Live verschwunden (zum Beispiel ein ersetztes Bild): kein Abbruch
  if [ "$rc" != "0" ] && [ "$rc" != "24" ]; then
    fail "rsync für public/$dir ist mit Code $rc abgebrochen. Der Stand bleibt in .partial, ein neuer Lauf setzt fort."
  fi
done

if [ "$DRY_RUN" = "1" ]; then
  step "Aufräumen (Trockenlauf)"
  note "Nach einem echten Lauf bleiben die neuesten $KEEP Sicherungen."
  if [ "$KEEP" -gt 1 ]; then KEEP_LATEST_DRY_RUN=1 keep_latest "$BACKUP_DIR" $(( KEEP - 1 )) "$STAMP_PATTERN"; fi
  ok "Trockenlauf beendet, nichts geladen, nichts gelöscht."
  exit 0
fi

step "Prüfen"
LOCAL_FILES=0
for dir in $DIRS; do
  [ -d "$PARTIAL/$dir" ] || fail "$PARTIAL/$dir fehlt nach dem Laden."
  LOCAL_FILES=$(( LOCAL_FILES + $(find "$PARTIAL/$dir" -type f | wc -l) ))
done
note "Dateien auf Live vor dem Lauf: $REMOTE_FILES, in der Sicherung: $LOCAL_FILES"
if [ "$LOCAL_FILES" -lt $(( REMOTE_FILES * 99 / 100 )) ]; then
  fail "Die Sicherung hat deutlich weniger Dateien als Live. Sie bleibt in .partial und zählt nicht; bitte neu starten."
fi
[ "$LOCAL_FILES" = "$REMOTE_FILES" ] || warn "Abweichung zur Zählung vor dem Lauf (Bilder wurden währenddessen auf Live geändert)."

STAMP="$(date +%Y%m%d-%H%M%S)"
[ ! -e "$BACKUP_DIR/$STAMP" ] || fail "$BACKUP_DIR/$STAMP gibt es schon. Die Sicherung liegt vollständig in .partial; bitte noch einmal starten."
{
  printf 'Sicherung der Shop-Bilder von Live\n'
  printf 'erstellt=%s\n' "$(date '+%Y-%m-%d %H:%M')"
  printf 'quelle=%s:%s/public\n' "$SSH_ALIAS" "$REMOTE_ROOT"
  printf 'ordner=%s\n' "$DIRS"
  printf 'dateien=%s\n' "$LOCAL_FILES"
  printf 'groesse_auf_live_kb=%s\n' "$REMOTE_KB"
} > "$PARTIAL/SICHERUNG.txt"
mv "$PARTIAL" "$BACKUP_DIR/$STAMP"

step "Aufräumen: die neuesten $KEEP Sicherungen bleiben"
keep_latest "$BACKUP_DIR" "$KEEP" "$STAMP_PATTERN"
for name in $(ls -1 "$BACKUP_DIR" | grep -E "^${STAMP_PATTERN}\$" | LC_ALL=C sort); do note "vorhanden: $name"; done
note "Platz für alle Sicherungen zusammen: $(human "$(du -sk "$BACKUP_DIR" | cut -f1)")"

ok "Bilder gesichert: $BACKUP_DIR/$STAMP ($LOCAL_FILES Dateien)"
