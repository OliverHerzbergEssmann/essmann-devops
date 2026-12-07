#!/usr/bin/env bash
#
# KERNs SFTP-Server vom Mac aus: anmelden (login) oder alles, was dort für uns sichtbar ist, auf den Mac sichern
# (backup). Läuft auf dem Mac, nie auf einem Server. Ohne Eingabe: das Passwort kommt aus der Umgebung und geht über
# SSH_ASKPASS an ssh, nie über die Befehlszeile.
#
# Schlüssel des Servers: bei jedem Lauf frisch per ssh-keyscan geholt. Nur Schlüssel, deren Fingerabdruck in
# KERN_HOST_KEYS steht (wie ESSY_KERN_SFTP_HOST_KEY in ESSYs .env.local), kommen in eine Wegwerf-known_hosts, und
# sftp verbindet mit StrictHostKeyChecking=yes nur gegen diese. Passt keiner, wird nicht angemeldet.
#
# backup liest auf KERNs Server nur (sftp get) und legt die Dateien unter BACKUP_DIR/<JJJJMMTT-HHMMSS>/ ab. Ein
# abgebrochener Lauf bleibt als .partial-<Zeitstempel> stehen und zählt nicht. Alte Sicherungen löscht das Skript nicht.
#
# Aufruf: kern-sftp.sh login [ordner]   |   kern-sftp.sh backup
#
# Umgebungsvariablen:
#   KERN_HOST, KERN_PORT (Vorgabe 22), KERN_USER, KERN_PASSWORD   Zugang, Pflicht außer dem Port
#   KERN_HOST_KEYS   erlaubte Fingerabdrücke ("SHA256:…", durch Komma getrennt), Pflicht
#   BACKUP_DIR       Zielordner auf dem Mac (absolut), Pflicht für backup

set -euo pipefail
source "$(cd "$(dirname "$0")/.." && pwd)/lib.sh"
umask 077

MODE="${1:-}"
case "$MODE" in login|backup) ;; *) fail "Aufruf: kern-sftp.sh login [ordner] | kern-sftp.sh backup" ;; esac
: "${KERN_HOST:?KERN_HOST fehlt}" "${KERN_USER:?KERN_USER fehlt}" "${KERN_HOST_KEYS:?KERN_HOST_KEYS fehlt}"
KERN_PORT="${KERN_PORT:-22}"
[ -n "${KERN_PASSWORD:-}" ] || fail "KERN_PASSWORD fehlt."

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
printf '%s' "$KERN_PASSWORD" > "$WORK/password"
unset KERN_PASSWORD

# ssh fragt das Programm aus SSH_ASKPASS mit dem Text der Frage. Nur eine Passwortfrage bekommt eine Antwort,
# alles andere (etwa eine Rückfrage zum Server-Schlüssel) wird abgelehnt.
cat > "$WORK/askpass" <<'EOF'
#!/bin/sh
case "$1" in *[Pp]assword*|*[Pp]asswort*) cat "$KERN_ASKPASS_FILE"; printf '\n' ;; *) exit 1 ;; esac
EOF
chmod 700 "$WORK/askpass"

# Server-Schlüssel holen und nur die erlaubten behalten
normalize() { printf '%s' "$1" | tr -d '[:space:]' | sed 's/^SHA256://'; }
allowed=",$(printf '%s' "$KERN_HOST_KEYS" | tr -d '[:space:]' | sed 's/SHA256://g'),"
ssh-keyscan -T 10 -p "$KERN_PORT" "$KERN_HOST" > "$WORK/scanned" 2>/dev/null || true
[ -s "$WORK/scanned" ] || fail "KERNs Server hat keinen Schlüssel geliefert (nicht erreichbar oder Port falsch)."
: > "$WORK/known_hosts"
offered=""
while IFS= read -r line; do
  case "$line" in ''|'#'*) continue ;; esac
  fp="$(printf '%s\n' "$line" | ssh-keygen -lf - 2>/dev/null | awk '{print $2}')" || continue
  [ -n "$fp" ] || continue
  offered="$offered $fp"
  case "$allowed" in *",$(normalize "$fp"),"*) printf '%s\n' "$line" >> "$WORK/known_hosts" ;; esac
done < "$WORK/scanned"
[ -s "$WORK/known_hosts" ] || fail "Keiner der Schlüssel des Servers passt zu ESSY_KERN_SFTP_HOST_KEY. Angeboten:$offered"

export SSH_ASKPASS="$WORK/askpass" SSH_ASKPASS_REQUIRE=force KERN_ASKPASS_FILE="$WORK/password"
OPTS=(
  -F none -P "$KERN_PORT" -o User="$KERN_USER"
  -o UserKnownHostsFile="$WORK/known_hosts" -o GlobalKnownHostsFile=/dev/null -o StrictHostKeyChecking=yes
  # Keine eigenen Schlüssel an KERN anbieten, nur das Passwort, und nur einmal
  -o PubkeyAuthentication=no -o IdentitiesOnly=yes -o IdentityAgent=none
  -o PreferredAuthentications=password,keyboard-interactive -o NumberOfPasswordPrompts=1
  -o ConnectTimeout=15 -o ServerAliveInterval=30
)

if [ "$MODE" = login ]; then
  remote="$KERN_HOST"
  [ -z "${2:-}" ] || remote="$KERN_HOST:$2"
  rc=0
  sftp "${OPTS[@]}" "$remote" || rc=$?
  exit "$rc"
fi

BACKUP_DIR="${BACKUP_DIR:?BACKUP_DIR fehlt (Zielordner auf dem Mac)}"
case "$BACKUP_DIR" in /*) ;; *) fail "BACKUP_DIR muss ein absoluter Pfad sein." ;; esac
stamp="$(date '+%Y%m%d-%H%M%S')"
mkdir -p "$BACKUP_DIR"
chmod 700 "$BACKUP_DIR"
part="$BACKUP_DIR/.partial-$stamp"
mkdir "$part"

step "Lade alles von KERNs SFTP-Server (nur lesend)"
# -b bricht beim ersten Fehler ab, setzt aber BatchMode=yes und damit kein Passwort. Das erste -o gewinnt bei ssh,
# deshalb steht BatchMode=no vor -b.
printf 'get -pR . .\n' > "$WORK/batch"
rc=0
(cd "$part" && sftp -o BatchMode=no -b "$WORK/batch" "${OPTS[@]}" "$KERN_HOST") > "$WORK/log" 2>&1 || rc=$?
if [ "$rc" -ne 0 ]; then
  sed -e '/^sftp> /d' -e '/^Fetching /d' -e '/^Retrieving /d' "$WORK/log" | tail -n 5 >&2
  if rmdir "$part" 2>/dev/null; then
    fail "sftp ist mit Code $rc abgebrochen, nichts geladen."
  fi
  fail "sftp ist mit Code $rc abgebrochen. Was schon da ist, liegt in $part (zählt nicht als Sicherung)."
fi

mv "$part" "$BACKUP_DIR/$stamp"
files="$(find "$BACKUP_DIR/$stamp" -type f | wc -l | tr -d ' ')"
dirs="$(find "$BACKUP_DIR/$stamp" -mindepth 1 -type d | wc -l | tr -d ' ')"
size="$(du -sh "$BACKUP_DIR/$stamp" | awk '{print $1}')"
ok "Gesichert: $files Dateien in $dirs Unterordnern, $size, nach $BACKUP_DIR/$stamp"
