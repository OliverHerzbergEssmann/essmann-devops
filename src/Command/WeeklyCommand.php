<?php declare(strict_types=1);

namespace Essmann\DevOps\Command;

use Essmann\DevOps\Command\Shop\ComposerUpdateCommand;
use Essmann\DevOps\Shell\Runner;
use Symfony\Component\Console\Attribute\AsCommand;
use Symfony\Component\Console\Command\Command;
use Symfony\Component\Console\Input\ArrayInput;
use Symfony\Component\Console\Input\InputInterface;
use Symfony\Component\Console\Input\InputOption;
use Symfony\Component\Console\Output\OutputInterface;
use Symfony\Component\Console\Style\SymfonyStyle;

/**
 * Die Montags-Routine für den Shop (Auftrag des Users, 30.11.2026: "jeden Montag die identische Routine",
 * vollautomatisch inklusive Live). Reiht die vorhandenen Befehle aneinander, damit nichts vergessen wird.
 */
#[AsCommand(
    name: 'weekly',
    description: 'Montags-Routine Shop: composer update auf Live, Composer und DB nach Stage und ddev, composer.lock auf main, Status, Sicherheitshinweise',
)]
final class WeeklyCommand extends OpsCommand
{
    private const COMMIT_MESSAGE = 'chore: sync composer files with live';

    protected function configure(): void
    {
        $this
            ->addOption('dry-run', null, InputOption::VALUE_NONE, 'Nur Trockenläufe: Updates auf Live und Plugin-Unterschiede zeigen, keine DB-Syncs, kein Commit')
            ->addOption('skip-live', null, InputOption::VALUE_NONE, 'composer update auf Live auslassen (Live wurde schon von Hand aktualisiert)')
            ->setHelp(<<<'HELP'
Reihenfolge, jeder Schritt nur, wenn der vorige nicht gescheitert ist:

  1. ops shop:composer:update live --yes   (Live-DB-Backup, composer update, Migrationen, plugin:update:all,
                                            Cache-Kette, Opcache, Smoke-Test; keine Updates: nichts passiert)
  2. ops shop:plugins:sync stage
  3. ops shop:db:sync stage                (ohne Kundendaten)
  4. ops shop:plugins:sync ddev            (schreibt composer.json/lock ins Shop-Repo)
  5. ops shop:db:sync ddev                 (ohne Kundendaten)
  6. composer.json/lock aus dem Shop-Repo auf main committen und pushen, über einen eigenen Worktree:
     der Branch und die Arbeitskopie des Shop-Repos bleiben unberührt (die geänderte Datei bleibt dort liegen)
  7. ops status
  8. ops audit                             (composer audit für Shop Live, ESSY prod und PIM prod; liest nur, läuft
                                            auch im Trockenlauf und nach einem gescheiterten Schritt; Hinweise
                                            stehen im Ergebnis, die Routine scheitert daran nicht)

Nicht enthalten (brauchen sudo oder eine Entscheidung): apt auf Stage, brew auf dem Mac, Updates von ESSY und PIM.

  ops weekly --dry-run
  ops weekly
  ops weekly --skip-live
HELP);
    }

    protected function execute(InputInterface $input, OutputInterface $output): int
    {
        $io = new SymfonyStyle($input, $output);
        $dryRun = (bool) $input->getOption('dry-run');
        $io->title('Montags-Routine Shop' . ($dryRun ? ' (Trockenlauf)' : '') . ' ' . date('Y-m-d H:i'));

        // Vorab alle drei Ziele prüfen: sonst wird Live aktualisiert und der Sync nach Stage scheitert (früh am Morgen
        // ohne VPN) oder ddev läuft nicht. Dann lieber gar nicht anfangen.
        $problems = $this->preflight($this->runner($output));
        if ($problems !== []) {
            $io->error(array_merge(['Vorabprüfung gescheitert, nichts geändert:'], $problems));

            return Command::FAILURE;
        }
        $io->text('Vorabprüfung: Live, Stage und ddev erreichbar.');

        /** @var list<array{string, string, float}> $results Schritt, Ergebnis, Dauer */
        $results = [];
        $failed = false;
        $step = function (string $label, string $command, array $args) use ($output, &$results, &$failed): int {
            if ($failed) {
                $results[] = [$label, 'ausgelassen', 0.0];

                return Command::FAILURE;
            }
            $start = microtime(true);
            $commandInput = new ArrayInput(['command' => $command] + $args);
            $commandInput->setInteractive(false);
            $rc = $this->getApplication()->find($command)->run($commandInput, $output);
            $text = match (true) {
                $rc === 0 => 'ok',
                $command === 'shop:composer:update' && $rc === ComposerUpdateCommand::NOTHING_TO_DO => 'keine Updates',
                default => 'FEHLER (Code ' . $rc . ')',
            };
            if (str_starts_with($text, 'FEHLER')) {
                $failed = true;
            }
            $results[] = [$label, $text, microtime(true) - $start];

            return $rc;
        };

        if ($input->getOption('skip-live')) {
            $results[] = ['composer update Live', 'ausgelassen (--skip-live)', 0.0];
        } else {
            $step('composer update Live', 'shop:composer:update', ['target' => 'live'] + ($dryRun ? ['--dry-run' => true] : ['--yes' => true]));
        }
        $step('Composer/Plugins Stage', 'shop:plugins:sync', ['target' => 'stage'] + ($dryRun ? ['--dry-run' => true] : []));
        if (!$dryRun) {
            $step('DB Stage', 'shop:db:sync', ['target' => 'stage']);
        }
        $step('Composer/Plugins ddev', 'shop:plugins:sync', ['target' => 'ddev'] + ($dryRun ? ['--dry-run' => true] : []));
        if (!$dryRun) {
            $step('DB ddev', 'shop:db:sync', ['target' => 'ddev']);
        }

        if (!$dryRun && !$failed) {
            $start = microtime(true);
            $commit = $this->commitComposerOnMain($this->runner($output), $io);
            $results[] = ['composer.lock auf main', $commit ?? 'FEHLER', microtime(true) - $start];
            $failed = $commit === null;
        }

        $statusInput = new ArrayInput(['command' => 'status', '--app' => 'shop']);
        $statusInput->setInteractive(false);
        $this->getApplication()->find('status')->run($statusInput, $output);

        // Liest nur, darum auch im Trockenlauf und nach einem Fehler: Lücken sollen jeden Montag sichtbar sein.
        $start = microtime(true);
        $auditInput = new ArrayInput(['command' => 'audit']);
        $auditInput->setInteractive(false);
        $auditRc = $this->getApplication()->find('audit')->run($auditInput, $output);
        $results[] = ['Sicherheitshinweise', match ($auditRc) {
            0 => 'keine',
            AuditCommand::FOUND => 'GEFUNDEN, siehe ops audit',
            default => 'nicht vollständig geprüft (Code ' . $auditRc . ')',
        }, microtime(true) - $start];

        $io->section('Ergebnis');
        $io->table(['Schritt', 'Ergebnis', 'Dauer'], array_map(
            static fn (array $r): array => [$r[0], $r[1], $r[2] > 0 ? sprintf('%d:%02d', intdiv((int) $r[2], 60), (int) $r[2] % 60) : ''],
            $results,
        ));
        if ($failed) {
            $io->error('Montags-Routine nicht vollständig, siehe Ausgabe des gescheiterten Schritts.');

            return Command::FAILURE;
        }
        if ($auditRc !== 0) {
            $io->warning('Montags-Routine fertig, aber composer audit hat etwas gemeldet, siehe Tabelle oben.');

            return Command::SUCCESS;
        }
        $io->success('Montags-Routine fertig.');

        return Command::SUCCESS;
    }

    /**
     * SSH nach Live und Stage, ddev-Projekt des Shops läuft (sonst einmal `ddev start`).
     *
     * @return list<string> gefundene Probleme
     */
    private function preflight(Runner $runner): array
    {
        $shop = $this->environments->app('shop');
        $problems = [];
        foreach (['live', 'stage'] as $name) {
            try {
                $runner->captureOn($shop->environment($name), 'true', 20);
            } catch (\Throwable $e) {
                $problems[] = sprintf('%s per SSH nicht erreichbar%s: %s', $name, $name === 'stage' ? ' (VPN?)' : '', trim(strtok($e->getMessage(), "\n") ?: ''));
            }
        }
        $repo = $shop->localRepo();
        $ddevRunning = static fn (): bool => str_contains((string) $runner->tryCapture('ddev describe -j', $repo, 60), '"status":"running"');
        if (!$ddevRunning()) {
            $runner->tryCapture('ddev start', $repo, 300);
            if (!$ddevRunning()) {
                $problems[] = 'ddev-Projekt essmann-shop läuft nicht und ließ sich nicht starten.';
            }
        }

        return $problems;
    }

    /**
     * composer.json und composer.lock aus der Arbeitskopie des Shop-Repos auf origin/main committen, in einem eigenen
     * Worktree: der Branch, auf dem der User gerade arbeitet, bleibt unberührt. Liefert eine Zeile fürs Ergebnis oder
     * null bei Fehler.
     */
    private function commitComposerOnMain(Runner $runner, SymfonyStyle $io): ?string
    {
        $repo = $this->environments->app('shop')->localRepo();
        $io->section('composer.json und composer.lock auf main');
        if ($runner->local('git fetch --quiet origin main', $repo) !== 0) {
            $io->error('git fetch origin main fehlgeschlagen.');

            return null;
        }
        $changed = [];
        foreach (['composer.json', 'composer.lock'] as $file) {
            $onMain = $runner->tryCapture('git show origin/main:' . $file, $repo);
            if ($onMain === null || $onMain !== (string) file_get_contents($repo . '/' . $file)) {
                $changed[] = $file;
            }
        }
        if ($changed === []) {
            $io->text('main hat schon diesen Stand.');

            return 'schon aktuell';
        }

        $worktree = sys_get_temp_dir() . '/essmann-ops-main-' . getmypid();
        if ($runner->local('git worktree add --quiet --detach ' . escapeshellarg($worktree) . ' origin/main', $repo) !== 0) {
            $io->error('Worktree für main ließ sich nicht anlegen.');

            return null;
        }
        try {
            foreach ($changed as $file) {
                if (!copy($repo . '/' . $file, $worktree . '/' . $file)) {
                    $io->error($file . ' ließ sich nicht in den Worktree kopieren.');

                    return null;
                }
            }
            $files = implode(' ', array_map('escapeshellarg', $changed));
            if ($runner->local('git add ' . $files . ' && git commit --quiet -m ' . escapeshellarg(self::COMMIT_MESSAGE), $worktree) !== 0) {
                $io->error('Commit auf main fehlgeschlagen.');

                return null;
            }
            $hash = trim($runner->tryCapture('git rev-parse --short HEAD', $worktree) ?? '?');
            if ($runner->local('git push --quiet origin HEAD:main', $worktree) !== 0) {
                $io->error('Push nach origin/main fehlgeschlagen (main ist inzwischen weiter?). Nichts gepusht.');

                return null;
            }
            $io->text(sprintf('%s auf origin/main: %s (%s)', $hash, self::COMMIT_MESSAGE, implode(', ', $changed)));

            return $hash . ' gepusht';
        } finally {
            $runner->local('git worktree remove --force ' . escapeshellarg($worktree), $repo);
        }
    }
}
