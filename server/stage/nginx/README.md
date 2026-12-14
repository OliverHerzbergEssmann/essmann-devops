# nginx auf Stage

`shopware.conf` ist die Kopie von `/etc/nginx/sites-available/shopware` auf dem Stage-Host (nginx 1.26.3), Stand 14.12.2026.
Die Datei gehört dort root und wird von keinem `ops`-Befehl ausgerollt: Dieses Repo ist die Vorlage, eingespielt wird von Hand.

## Bilder und PDFs

Die Stage-Datenbank ist eine Kopie von Live, die Dateien dazu liegen nur auf Live. Stage liefert `/media/` und `/thumbnail/`
deshalb so aus: erst die lokale Datei aus `/var/www/shopware/public`, und nur was dort fehlt von `www.essmann-shop.com`
(`try_files $uri @live_files`). So kommen auch Dateien an, die nur auf Stage hochgeladen wurden (PIM, Admin).

Im `@live_files`-Block steht hinter dem Host von `proxy_pass` kein Pfad. Das ist Absicht: nginx reicht die Anfrage dann
unverändert und kodiert weiter, Dateinamen mit Leerzeichen kommen bei Live heil an.

Der Host steht seit 14.12.2026 in einer Variable (`set $live_host`), dazu `resolver` mit dem DNS-Server aus
`/etc/resolv.conf` (172.20.1.1) und `ipv6=off` (Stage hat kein IPv6). So löst nginx den Namen erst bei der Anfrage auf.
Vorher löste nginx ihn beim Start auf; nach dem Reboot am 14.12. war DNS noch nicht bereit, nginx startete nicht und
Stage-Shop und ESSY waren weg. Ändert sich der DNS-Server von Stage, muss die `resolver`-Zeile mit.

## Abgleich

Im Mac-Terminal, im Ordner `~/code/essmann-devops`. Keine Ausgabe heißt: Server und Repo sind gleich.

```bash
ssh stage cat /etc/nginx/sites-available/shopware | diff - server/stage/nginx/shopware.conf
```

## Einspielen

Alle Befehle im Mac-Terminal, im Ordner `~/code/essmann-devops`. sudo fragt nach dem Passwort für Stage.

Datei hochladen:

```bash
scp server/stage/nginx/shopware.conf stage:nginx-shopware.new
```

Alten Stand mit Uhrzeit sichern und die neue Datei einsetzen:

```bash
ssh -t stage 'sudo cp -p /etc/nginx/sites-available/shopware /etc/nginx/sites-available/shopware.bak-$(date +%Y%m%d-%H%M%S) && sudo cp ~/nginx-shopware.new /etc/nginx/sites-available/shopware'
```

Prüfen:

```bash
ssh -t stage 'sudo nginx -t'
```

Nur wenn die Prüfung „successful“ meldet, neu laden:

```bash
ssh -t stage 'sudo systemctl reload nginx'
```

Danach eine Datei abrufen, die nur auf Stage liegt, und eine, die nur Live hat: beide müssen mit 200 kommen.
