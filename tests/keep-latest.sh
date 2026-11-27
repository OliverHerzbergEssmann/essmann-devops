#!/usr/bin/env bash
# Prüft keep_latest aus scripts/lib.sh in einem Wegwerf-Ordner. Aufruf: bash tests/keep-latest.sh
set -euo pipefail
source "$(cd "$(dirname "$0")/.." && pwd)/scripts/lib.sh"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILED=0
expect() { # <beschreibung> <erwartet> <tatsächlich>
  if [ "$2" = "$3" ]; then printf 'ok    %s\n' "$1"; else printf 'FEHLT %s\n      erwartet: %s\n      war:      %s\n' "$1" "$2" "$3"; FAILED=1; fi
}
names() { ls -1 "$1" | LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//'; }
STAMP='[0-9]{8}-[0-9]{6}'

# Ordner mit Zeitstempel-Namen: die drei neuesten bleiben
D="$TMP/media"; mkdir -p "$D"
for s in 20261101-100000 20261105-100000 20261110-100000 20261120-100000 20261126-100000; do mkdir -p "$D/$s/media"; echo x > "$D/$s/media/a.jpg"; done
mkdir "$D/.partial"; echo y > "$D/notiz.txt"
keep_latest "$D" 3 "$STAMP" > /dev/null
expect 'behält die drei neuesten Ordner, lässt Fremdes stehen' '.partial 20261110-100000 20261120-100000 20261126-100000 notiz.txt' "$(ls -1A "$D" | LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//')"

# Dateien: Dumps, das Muster trifft nur die eigenen
D="$TMP/db"; mkdir -p "$D"
for s in 20261101-100000 20261105-100000 20261110-100000 20261120-100000; do echo x > "$D/essmann-live-backup-$s.sql.gz"; done
echo x > "$D/essmann-live-backup-handkopie.sql.gz"; echo x > "$D/anderes-20260101-000000.sql.gz"
keep_latest "$D" 3 "essmann-live-backup-$STAMP\\.sql\\.gz" > /dev/null
expect 'löscht nur den ältesten eigenen Dump' 'anderes-20260101-000000.sql.gz essmann-live-backup-20261105-100000.sql.gz essmann-live-backup-20261110-100000.sql.gz essmann-live-backup-20261120-100000.sql.gz essmann-live-backup-handkopie.sql.gz' "$(names "$D")"

# Weniger Einträge als erlaubt: nichts passiert
keep_latest "$D" 3 "essmann-live-backup-$STAMP\\.sql\\.gz" > /dev/null
expect 'zweiter Lauf ändert nichts' '5' "$(ls -1 "$D" | wc -l | tr -d ' ')"

# Trockenlauf löscht nichts
D="$TMP/dry"; mkdir -p "$D/20261101-100000" "$D/20261102-100000"
OUT="$(KEEP_LATEST_DRY_RUN=1 keep_latest "$D" 1 "$STAMP")"
expect 'Trockenlauf lässt alles stehen' '20261101-100000 20261102-100000' "$(names "$D")"
expect 'Trockenlauf nennt den ältesten' '    würde löschen: 20261101-100000' "$OUT"

# Leerzeichen im Namen eines fremden Eintrags stören nicht
D="$TMP/space"; mkdir -p "$D/20261101-100000" "$D/20261102-100000" "$D/alte kopie 20261001-100000"
keep_latest "$D" 1 "$STAMP" > /dev/null
expect 'Namen mit Leerzeichen bleiben stehen' '20261102-100000 alte kopie 20261001-100000' "$(ls -1 "$D" | LC_ALL=C sort | tr '\n' '|' | sed 's/|$//' | tr '|' ' ')"

# Fehlender Ordner ist kein Fehler
keep_latest "$TMP/gibt-es-nicht" 3 "$STAMP"
expect 'fehlender Ordner ist kein Fehler' '0' "$?"

# Ungültige Angaben brechen ab, ohne zu löschen
D="$TMP/guard"; mkdir -p "$D/20261101-100000" "$D/20261102-100000"
( keep_latest "$D" 0 "$STAMP" ) > /dev/null 2>&1 && RC=0 || RC=$?
expect 'Anzahl 0 bricht ab' '1' "$RC"
( keep_latest "$D" abc "$STAMP" ) > /dev/null 2>&1 && RC=0 || RC=$?
expect 'Anzahl ohne Zahl bricht ab' '1' "$RC"
( cd "$TMP" && keep_latest "guard" 1 "$STAMP" ) > /dev/null 2>&1 && RC=0 || RC=$?
expect 'relativer Pfad bricht ab' '1' "$RC"
expect 'nach den Abbrüchen ist nichts gelöscht' '20261101-100000 20261102-100000' "$(names "$D")"

[ "$FAILED" = "0" ] && printf '\nAlle Prüfungen bestanden.\n' || { printf '\nMindestens eine Prüfung ist fehlgeschlagen.\n'; exit 1; }
