# essmann-devops

`ops` ist die DevOps-Konsole für den ESSMANN Shop (Shopware 6.6, Repo `essmann-shop`) und ESSY (Symfony, Repo `kern-poc`). Das PIM (Symfony, Repo `essmann-pim`) zeigt `ops status` nur an, deployt wird es per GitHub Actions bei jedem Push auf `main`.
Sie läuft auf dem Mac und steuert Stage und Live per SSH. Die Server-Skripte liegen hier unter `scripts/` und werden
bei jedem Aufruf hochgeladen und ausgeführt: nichts wird mehr nach `/usr/local/bin` kopiert, dieses Repo ist die einzige Quelle.

## Einrichtung

```bash
cd ~/code/essmann-devops
composer install
ln -sf ~/code/essmann-devops/bin/ops /opt/homebrew/bin/ops   # optional, dann reicht `ops`
```

Voraussetzungen: PHP 8.3 und Composer auf dem Mac, die SSH-Aliasse `stage` und `prod` aus `~/.ssh/config`
(mit Agent-Forwarding für `stage`), VPN für Stage, ddev-Projekte `essmann-shop` und `kern-poc`.
Keine Zugangsdaten in diesem Repo: Datenbank-Zugänge liest jedes Skript auf dem Zielsystem aus dessen `.env.local`.

## Befehle

| Befehl | Was passiert |
|---|---|
| `ops status` | Zustand aller Umgebungen: HTTP, Shopware/Symfony-Version, offene Core-Migrationen (mit Warnung), PHP, ShopPlugin, composer.lock, Checkout, letzter Deploy, letzter DB-Sync, letzter Plugin-Sync, Branch-Abstände; für ESSY und PIM `main -> prod` (Commits auf origin/main, die noch nicht deployt sind); fürs PIM außerdem offene Migrationen, Messenger-Worker, Release und Commit des letzten Deploys (Commit aus dem letzten erfolgreichen Lauf von `deploy.yml`, braucht `gh`) und Datenbankgröße. `--watch=30`, `--json`, `--app=shop\|essy\|pim` |
| `ops shop:db:sync stage\|ddev` | Live-DB und Fremd-Plugins ins Ziel. Ohne Kundendaten, Captcha aus, URLs umgeschrieben, admin/shopware, kein Tracking, Mailer auf Mailpit, PayPal/Mollie/Amazon Pay aus; auf Stage danach automatisch `shop:payments:sandbox`, auf ddev bleibt es bei Vorkasse und Rechnung. API-Integrationen des Ziels (PIM, ESSY) bleiben mit ihren Schlüsseln erhalten. `--with-customer-data`, `--without-sandbox-payments` (nur stage) |
| `ops shop:plugins:sync stage\|ddev` | Fremd-Plugin-Ordner per rsync und `composer.json`/`composer.lock` von Live (Live ist die Composer-Wahrheit), dann `composer install`, Core-Migrationen und Cache-Kette, auf Stage auch Opcache. `--dry-run` zeigt Datei- und Paket-Unterschiede |
| `ops shop:composer:push stage\|live` | Gegenrichtung zu `shop:plugins:sync`, für Core-Updates (ddev, dann Stage, dann Live): lädt `composer.json`/`composer.lock` aus dem Shop-Repo hoch, sichert den alten Stand, `composer install` (Dev-Pakete wie bisher auf dem Ziel), `plugin:refresh`, Core-Migrationen, Opcache, Assets, Theme, Cache, Redis-Pools, Opcache, Smoke-Test. live: nur committeter Stand und nur, wenn Stage denselben `composer.lock` hat; vorher Trockenlauf, Rückfrage, Live-DB-Backup. `--dry-run` zeigt die Paket-Unterschiede |
| `ops shop:composer:update live` | Ersetzt das `composer u` von Hand auf Live: `composer update --dry-run` (keine Updates: fertig), Rückfrage (`--yes` ohne), Live-DB-Backup, alten Composer-Stand sichern, `composer update` (Dev-Pakete wie bisher, `--no-scripts`; scheitert es, wird der alte Stand wieder installiert), `plugin:refresh`, Core-Migrationen, Opcache (vor `plugin:update:all`, sonst 500er durch alten und neuen Bytecode gemischt), `plugin:update:all`, Assets, Theme, Cache, Redis-Pools, Opcache, Smoke-Test. `--dry-run`, `--skip-backup` |
| `ops audit` | Sicherheitshinweise: holt `composer.json`/`composer.lock` lesend von Shop Live (mit Dev-Paketen, wie dort installiert), ESSY prod und PIM prod (je `--no-dev`) und prüft sie auf dem Mac mit `composer audit --locked`. Tabelle mit Anzahl, höchster Schwere und Paketen je Anwendung. Rückgabe 0 ohne Hinweise, 3 mit Hinweisen, 1 wenn ein Ziel nicht prüfbar war (zum Beispiel Stage ohne VPN für ESSY). |
| `ops weekly` | Montags-Routine Shop: Vorabprüfung (SSH Live und Stage, ddev läuft), `shop:composer:update live --yes`, `shop:plugins:sync` und `shop:db:sync` für Stage und ddev, dann `composer.json`/`composer.lock` aus dem Shop-Repo per eigenem Worktree auf `main` committen und pushen (der Branch der Arbeitskopie bleibt unberührt), `status`, zuletzt `audit` (auch im Trockenlauf und nach einem Fehler; Hinweise stehen im Ergebnis und als Warnung, die Routine scheitert daran nicht). Bricht beim ersten Fehler ab. Läuft jeden Montag früh als geplante Claude-Aufgabe „Montags-Routine“, die danach ESSY und PIM aktualisiert. `--dry-run`, `--skip-live` |
| `ops shop:deploy stage` | origin/main nach stage bringen (Fast-Forward-Push, sonst Merge in eigenem Worktree, der Arbeitsbaum bleibt unberührt; nur lokal vorhandene Commits in main gehen nicht mit und werden angezeigt), auf Stage: Plugins inkl. EssmannFaq-Submodule, composer install, Core- und Plugin-Migrationen (bei neuer Plugin-Version `plugin:update`), `scheduled-task:register`, Cache-Kette, Opcache. Keine Tests |
| `ops shop:deploy live` | Zeigt die Commits `origin/release..origin/stage`, prüft ShopPlugin-Version gegen CHANGELOG, stuft den Diff `origin/release...origin/stage` ein (nur Darstellung: Schnell-Set `npm run smoke:stage`, sonst volle Suite `npm run cy:stage:parallel` in zwei Spuren; Root-`composer.json`/`composer.lock` zählen als Darstellung, wenn sie dem Stand auf Live gleichen; Muster in `src/Shell/ReleaseScope.php`, Befehle unter `shop.e2e` in `config/environments.yaml`), zeigt die auslösenden Dateien, lässt den Lauf gegen Stage laufen und bricht bei Rot ab, fragt erst dann nach, bringt origin/stage nach release wie oben (pre-push-Hook fragt `yes`), Live-DB-Backup (Kopie nach `~/Backups/essmann-shop/db/`, auf dem Mac und auf Live bleiben die neuesten 3), dann auf Live der Ablauf aus DEPLOYMENT.md mit Plugin-Backup (die neuesten 3 bleiben), Core- und Plugin-Migrationen (nach einem Core-Update Pflicht vor Cache und Opcache), bei neuer Plugin- oder Theme-Version Opcache-Reset vor `plugin:update` (sonst 500er im neuen Cache-Ordner), Cache-Kette, Opcache und Smoke-Test. `--dry-run` (nur Commits, Version, Testumfang), `--tests-done` (Lauf schon grün), `--skip-merge` (keine Einstufung, keine Tests), `--with-category-content` |
| `ops shop:cleanup ddev\|stage\|live` | Löscht alte Logfiles (`var/log`), alte Exporte und den alten Google-Feed (`files/export`) und ruft `import-export:delete-expired` auf. Alt = älter als `--days` (Vorgabe 7). Erst Trockenlauf, auf stage und live dann Rückfrage. `--dry-run`, `--yes`, `--days`, `--feed-pattern` (Vorgabe `*google*`) |
| `ops shop:media:backup` | Sichert alle Bilder von Live (`public/media` mit Originalen und PDFs, `public/thumbnail`) auf den Mac nach `~/Backups/essmann-shop/media/<Zeitstempel>/`. Auf Live nur lesend. Unverändertes wird als Hardlink auf die vorige Sicherung gelegt, die neuesten 3 Sicherungen bleiben, ein abgebrochener Lauf wird fortgesetzt. Läuft nur auf Zuruf, kein Deploy ruft es auf. `--dry-run`, `--no-thumbnails`, `--keep` |
| `ops shop:payments:sandbox stage` | Stellt PayPal (Sandbox), Mollie (Testmodus) und Amazon Pay (Sandbox) auf Stage um, global und je Verkaufskanal, prüft das und schaltet erst dann dieselben Zahlarten ein wie auf Live (auf Live nur lesend). Fällt die Prüfung durch, sind alle drei aus. Danach die Cache-Kette. Die Zugänge kommen mit dem Live-Dump; für PayPal gilt stattdessen die eigene Sandbox-App aus `~/.essmann-ops/paypal-sandbox.env` auf dem Stage-Server (`PAYPAL_SANDBOX_CLIENT_ID=`, `PAYPAL_SANDBOX_CLIENT_SECRET=`, Rechte 600), wenn PayPal sie annimmt. |
| `ops essy:deploy` | origin/main auf den Server: Dateien kopieren, `composer install --no-dev`, alten Cache leeren, Konfiguration prüfen, DB sichern, Migrationen, Assets, Cache, Web-Test auf `/login`. `--force` |
| `ops essy:kern:sftp [ordner]` | Anmeldung an KERNs SFTP-Server ohne Eingabe: Host, Port, Benutzer, Passwort und Fingerabdruck aus `ESSY_KERN_SFTP_*` in `kern-poc/.env.local` auf dem Mac. Das Passwort geht über `SSH_ASKPASS` an ssh, nie in die Befehlszeile; angemeldet wird nur, wenn der Server-Schlüssel zu `ESSY_KERN_SFTP_HOST_KEY` passt; eigene SSH-Schlüssel werden KERN nicht angeboten. `ordner` = Startordner (zum Beispiel `IN`). Auf KERNs Server nichts löschen oder verschieben. `--env-file` |
| `ops essy:kern:backup` | Sichert alles, was der ESSY-Benutzer auf KERNs SFTP-Server sieht (rekursiv, mit Zeitstempeln), nach `~/Backups/essy/kern/<Zeitstempel>/`. Auf KERNs Server nur lesend, Zugang wie `essy:kern:sftp`. Alte Sicherungen bleiben stehen. `--env-file` |

Jeder Deploy und Sync schreibt eine Marker-Datei (`~/.essmann-ops/<app>/last-deploy`, `last-sync`, `last-plugins`, `last-composer`)
im Home des Deploy-Benutzers auf dem jeweiligen System. `ops status` liest sie. Umgebungen, Pfade und Benutzer
stehen in `config/environments.yaml`.

## Sicherungen auf dem Mac

Zentraler Ordner: `~/Backups/essmann-shop` (`backup.dir` in `config/environments.yaml`), nur für den eigenen Benutzer lesbar.

| Unterordner | Inhalt | Entsteht durch | Es bleiben |
|---|---|---|---|
| `db/` | `essmann-live-backup-<Zeitstempel>.sql.gz`, Dump der Live-Datenbank mit Kundendaten | `ops shop:deploy live`, `ops shop:composer:push live` | die neuesten 3 (`backup.keep`) |
| `media/` | `<Zeitstempel>/media` und `<Zeitstempel>/thumbnail`, vollständige Kopie der Bilder von Live | `ops shop:media:backup`, nur auf Zuruf | die neuesten 3 |

Für ESSY gibt es `~/Backups/essy` (`backup.dir` bei `essy`), ebenfalls nur für den eigenen Benutzer lesbar:

| Unterordner | Inhalt | Entsteht durch | Es bleiben |
|---|---|---|---|
| `kern/` | `<Zeitstempel>/`, vollständige Kopie von KERNs SFTP-Server (unsere Bestelldateien, KERNs Antworten), mit Bestell- und Kundendaten | `ops essy:kern:backup`, nur auf Zuruf | alle, ops löscht hier nichts |

Auf Live bleiben seit 30.11.2026 ebenfalls nur die neuesten 3 (`backup.keep`): die DB-Dumps in `~/backups/` (erst
gelöscht, wenn die neue Kopie vollständig auf dem Mac liegt) und die Plugin-Backups `~/plugins-backup-*.tar.gz` des
Live-Deploys (nach dem neuen Backup). Scheitert das Aufräumen dort, gibt es nur eine Warnung. Die Bilder bleiben bei einem Deploy
auf Live und werden nicht mitgezogen. Die Dumps aus der Zeit davor liegen noch unter `essmann-shop/var/` und werden von
`ops` nicht angefasst. Aufräumen heißt: Nach einem erfolgreichen Lauf werden ältere Sicherungen mit Zeitstempel-Namen
gelöscht, alles andere im Ordner bleibt stehen (`keep_latest` in `scripts/lib.sh`, Prüfung mit `bash tests/keep-latest.sh`).

Bilder zurückspielen (nur nach Auftrag, schreibt auf Live): die gewünschte Sicherung per `rsync -rlt` aus
`media/<Zeitstempel>/media/` nach `public/media/` auf Live kopieren, Thumbnails entsprechend.

## Was wo läuft

- **Shop Stage:** Checkout `/home/herzberg/monorepo` (Branch `stage`), Docroot `/var/www/shopware`, Console als `www-data` per sudo.
  Bilder und PDFs liefert Stage erst lokal aus und holt nur Fehlendes von Live. Der nginx-vhost dazu liegt als Kopie unter
  `server/stage/nginx/` und wird von Hand eingespielt, siehe [server/stage/nginx/README.md](server/stage/nginx/README.md).
- **Shop Live:** Checkout `~/essmann-shop-release` (Branch `release`), Docroot der Hosting-Umgebung, Git über den GitHub-Key des Servers.
- **ESSY Produktion:** läuft auf dem Stage-Host unter `/var/www/kern-poc`, Code gehört `herzberg`, `var/` gehört `www-data`.
  Der Aufbau mit Release-Ordnern und eigenem Benutzer aus `kern-poc/bin/deploy.sh` wartet auf die Einrichtung durch die IT;
  bis dahin deployt `ops essy:deploy` in die laufende Installation.
- **PIM Produktion:** Container auf der NUC (SSH-Alias `pim`), Deployer-Releases unter `/var/www/essmann-pim/releases`, `current`
  zeigt aufs aktive. Deployt GitHub Actions (`deploy.yml`, Runner im Container) bei jedem Push auf `main`; `ops` liest dort nur.

## Geheimnisse

ESSY hält seine Geheimnisse (SelectLine-Passwort und -AppKey, Shop-API-Zugang, `APP_SECRET`) seit 21.10.2026 im
**Symfony Secrets Vault** (`kern-poc/config/secrets/<env>/`, verschlüsselt committed). Der Server entschlüsselt mit der Zeile
`SYMFONY_DECRYPTION_SECRET` in seiner `.env.local`; `ops essy:deploy` rollt die Vault-Dateien mit `config/` automatisch aus und
lässt private Schlüssel im Ziel in Ruhe. Neuer Wert: `ddev exec bin/console secrets:set NAME --env=prod` im kern-poc, committen,
`ops essy:deploy`. Einzelheiten: `kern-poc/AGENTS.md`, Abschnitt „Geheimnisse“. Die `.env.local` des Shops auf ddev, Stage und Live
bleiben serverspezifisch und werden nicht ausgerollt. `ops` selbst braucht keine Geheimnisse, nur die SSH-Schlüssel.

## Regeln

- Live ist nie Ziel eines Syncs. Ziele sind Stage und ddev.
- Kein Zwischen-Deploy auf Stage: erst in ddev testen, Stage in einem Rutsch. Die volle e2e-Suite läuft vor dem Release-Merge (Repo `e2e`, `npm run cy:stage:parallel`), nicht automatisch.
- `release` hat im Shop-Repo einen pre-push-Hook, der mit `yes` bestätigt werden will. `ops shop:deploy live` lässt ihn bewusst stehen.
- Was die einzelnen Schritte warum tun (Cache-Schichten, Opcache, Reihenfolge), steht in `essmann-shop/DEPLOYMENT.md`.
