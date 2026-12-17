<?php declare(strict_types=1);

namespace Essmann\DevOps\Command\Shop;

use Essmann\DevOps\Command\OpsCommand;
use Essmann\DevOps\Config\App;
use Essmann\DevOps\Shell\BranchPromotion;
use Essmann\DevOps\Shell\ReleaseScope;
use Essmann\DevOps\Shell\Runner;
use Essmann\DevOps\Shell\ShellException;
use Symfony\Component\Console\Attribute\AsCommand;
use Symfony\Component\Console\Command\Command;
use Symfony\Component\Console\Input\InputArgument;
use Symfony\Component\Console\Input\InputInterface;
use Symfony\Component\Console\Input\InputOption;
use Symfony\Component\Console\Output\OutputInterface;
use Symfony\Component\Console\Style\SymfonyStyle;

#[AsCommand(
    name: 'shop:deploy',
    description: 'Shop auf Stage (main -> stage) oder Live (stage -> release) deployen',
)]
final class DeployCommand extends OpsCommand
{
    protected function configure(): void
    {
        $this
            ->addArgument('target', InputArgument::REQUIRED, 'stage oder live')
            ->addOption('skip-merge', null, InputOption::VALUE_NONE, 'Branch nicht mergen und pushen, nur den Server-Teil ausführen')
            ->addOption('skip-backup', null, InputOption::VALUE_NONE, 'Nur live: kein Live-DB-Backup vorab (nicht empfohlen)')
            ->addOption('with-category-content', null, InputOption::VALUE_NONE, 'Nur live: Kategorie-Inhalte und FAQ neu importieren (DEPLOYMENT.md Schritt 9)')
            ->addOption('tests-done', null, InputOption::VALUE_NONE, 'Nur live: der passende e2e-Lauf gegen Stage ist schon grün gelaufen, nicht noch einmal starten')
            ->addOption('dry-run', null, InputOption::VALUE_NONE, 'Nur live: Commits, Versionsprüfung und Testumfang zeigen, dann aufhören (keine Tests, kein Push)')
            ->setHelp(<<<'HELP'
stage: bringt origin/main nach stage und führt auf dem Stage-Server den Deploy aus (Plugins per rsync inkl.
       EssmannFaq-Submodule, composer install, Migrationen, Scheduled Tasks, Cache-Kette, Opcache). Keine e2e-Tests.
       Quelle ist origin/main, nicht das lokale main: nur lokal vorhandene Commits gehen nicht mit und werden angezeigt.
live:  zeigt, welche Commits live gehen (origin/release..origin/stage), prüft die ShopPlugin-Version gegen den
       CHANGELOG, stuft den Diff origin/release...origin/stage ein und lässt die passende e2e-Suite gegen Stage
       laufen: nur Darstellung (Muster in src/Shell/ReleaseScope.php) das Schnell-Set, sonst die volle Suite.
       Rot bricht ab. Danach fragt er nach, bringt origin/stage nach release (der pre-push-Hook fragt noch einmal
       mit "yes"), zieht das Live-DB-Backup und führt auf Live den Ablauf aus DEPLOYMENT.md aus, mit
       Plugin-Backup, Cache-Kette, Opcache-Reset und Smoke-Test.
Beide bringen den Branch per Fast-Forward-Push weiter; geht das nicht, läuft der Merge in einem eigenen Worktree.
Der Arbeitsbaum des Shop-Repos wird nie ausgecheckt, offene Änderungen dort stören nicht.

  ops shop:deploy stage
  ops shop:deploy live
  ops shop:deploy live --dry-run           # nur zeigen, was live ginge und welcher Testlauf fällig ist
  ops shop:deploy live --tests-done        # der angezeigte Testlauf ist schon grün gelaufen
  ops shop:deploy live --skip-merge        # release ist schon gepusht (keine Einstufung, keine Tests)
HELP);
    }

    protected function execute(InputInterface $input, OutputInterface $output): int
    {
        $io = new SymfonyStyle($input, $output);
        $target = (string) $input->getArgument('target');
        if (!in_array($target, ['stage', 'live'], true)) {
            return $this->failure($io, 'Ziel muss stage oder live sein.');
        }
        $shop = $this->environments->app('shop');
        $runner = $this->runner($output);

        return $target === 'stage'
            ? $this->deployStage($io, $runner, $shop, (bool) $input->getOption('skip-merge'))
            : $this->deployLive($io, $runner, $shop, $input);
    }

    private function deployStage(SymfonyStyle $io, Runner $runner, App $shop, bool $skipMerge): int
    {
        $env = $shop->environment('stage');
        $repo = $shop->localRepo();
        $io->title('Shop -> Stage');

        if (!$skipMerge) {
            $runner->capture('git fetch origin --quiet', $repo);
            $promotion = new BranchPromotion($runner, $repo);
            $pending = $promotion->pending('origin/main', 'stage');
            if ($pending === '') {
                $io->text('origin/main hat nichts, was nicht schon auf stage ist.');
            } else {
                $io->section('Geht neu auf Stage (origin/main, noch nicht in origin/stage)');
                $io->writeln($pending);
            }
            $localOnly = $promotion->localOnly('main');
            if ($localOnly !== '') {
                $io->note("Nicht dabei, weil nur im lokalen main (nicht gepusht):\n" . $localOnly);
            }
            if ($promotion->behindCount('origin/main', 'stage') > 0 && $promotion->promote($io, 'origin/main', 'stage') !== 0) {
                return Command::FAILURE;
            }
        }

        $io->section('Deploy auf dem Stage-Server');
        $rc = $runner->script($env, 'shop/deploy-stage.sh', $this->scriptEnv($env), [], true);
        if ($rc !== 0) {
            return $this->failure($io, sprintf('Stage-Deploy ist mit Code %d abgebrochen.', $rc));
        }
        $io->success('Stage deployt (ohne Tests). Passende Specs bei Bedarf gezielt laufen lassen.');

        return Command::SUCCESS;
    }

    private function deployLive(SymfonyStyle $io, Runner $runner, App $shop, InputInterface $input): int
    {
        $env = $shop->environment('live');
        $repo = $shop->localRepo();
        $io->title('Shop -> LIVE');
        $dryRun = (bool) $input->getOption('dry-run');
        if ($dryRun && $input->getOption('skip-merge')) {
            return $this->failure($io, '--dry-run zeigt, was beim Merge live ginge, und passt nicht zu --skip-merge.');
        }
        $runner->capture('git fetch origin --quiet', $repo);

        if (!$input->getOption('skip-merge')) {
            $pending = trim($runner->capture('git log --no-merges --oneline origin/release..origin/stage', $repo));
            $notOnStage = trim($runner->capture('git log --no-merges --oneline origin/stage..origin/main', $repo));
            if ($pending === '') {
                $io->text('origin/release steht schon auf dem Stand von origin/stage.');
            } else {
                $io->section('Geht LIVE (origin/stage, noch nicht in origin/release)');
                $io->writeln($pending);
                $io->text(sprintf('%d Commit(s).', substr_count($pending, "\n") + 1));
            }
            if ($notOnStage !== '') {
                $io->note("Nicht dabei, weil noch nicht auf stage:\n" . $notOnStage);
            }

            // Das Theme hat seit 2.0.0 eine eigene Version. Solange stage noch das Vorgänger-Theme hat, fehlt der Ordner.
            $plugins = array_filter(
                ['ShopPlugin', 'EssmannTheme'],
                static fn (string $plugin): bool => $runner->tryCapture(sprintf('git show origin/stage:custom/plugins/%s/composer.json', $plugin), $repo) !== null,
            );
            foreach ($plugins as $plugin) {
                $version = $this->versionCheck($io, $runner, $repo, 'origin/stage', $plugin);
                if ($version === null) {
                    return Command::FAILURE;
                }
                $io->text(sprintf('%s-Version auf stage: %s', $plugin, $version));
                $this->warnAboutUnchangedVersion($io, $runner, $repo, $plugin, $version);
            }

            // composer.json/composer.lock zählen als Darstellung, wenn sie dem Stand auf Live gleichen (nur lesend).
            $liveFile = static fn (string $file): ?string => $runner->tryCaptureOn($env, 'cat ' . escapeshellarg(rtrim($env->root, '/') . '/' . $file));
            $scope = ReleaseScope::fromGit($runner, $repo, 'origin/release', 'origin/stage', $liveFile);
            $this->showScope($io, $scope);
            if ($dryRun) {
                $io->text('Trockenlauf: keine Tests, keine Rückfrage, nichts gepusht.');

                return Command::SUCCESS;
            }
            if (!$this->releaseTests($io, $runner, $shop, $scope, (bool) $input->getOption('tests-done'))) {
                return Command::FAILURE;
            }

            if (!$io->confirm('Diesen Stand live bringen? (release auf stage setzen und pushen)', false)) {
                $io->text('Abgebrochen, nichts passiert.');

                return Command::SUCCESS;
            }
            $promotion = new BranchPromotion($runner, $repo);
            if ($promotion->behindCount('origin/stage', 'release') > 0 && $promotion->promote($io, 'origin/stage', 'release') !== 0) {
                return Command::FAILURE;
            }
        } elseif (!$io->confirm('Ohne Merge: den Stand von origin/release jetzt auf Live deployen?', false)) {
            return Command::SUCCESS;
        }

        if (!$input->getOption('skip-backup')) {
            $io->section(sprintf('Live-DB-Backup (bleibt auf Live, Kopie nach %s, dort die neuesten %d)', $shop->localBackupDir('db'), $shop->backupKeep));
            $rc = $runner->script($shop->environment('ddev'), 'shop/live-db-backup.sh', ['LOCAL_DIR' => $shop->localBackupDir('db'), 'KEEP' => (string) $shop->backupKeep], [], false);
            if ($rc !== 0) {
                return $this->failure($io, 'Live-DB-Backup fehlgeschlagen, Deploy abgebrochen.');
            }
        }

        $io->section('Deploy auf dem Live-Server');
        $scriptEnv = $this->scriptEnv($env) + [
            'WITH_CATEGORY_CONTENT' => $input->getOption('with-category-content') ? '1' : '0',
            'SMOKE_LISTING_PATH' => (string) ($shop->smoke['listing_path'] ?? '/'),
            'SMOKE_PRODUCT_PATH' => (string) ($shop->smoke['product_path'] ?? ''),
            'BACKUP_KEEP' => (string) $shop->backupKeep,
        ];
        $rc = $runner->script($env, 'shop/deploy-live.sh', $scriptEnv, [], true);
        if ($rc === 2) {
            $io->warning('Live deployt, aber der Smoke-Test hat Befunde. Bitte die Seite prüfen, Rückweg siehe Ausgabe.');

            return Command::FAILURE;
        }
        if ($rc !== 0) {
            return $this->failure($io, sprintf('Live-Deploy ist mit Code %d abgebrochen. Live läuft, bis zum Rsync, auf dem alten Stand; danach hilft das Plugin-Backup.', $rc));
        }
        $io->success('Live deployt. Smoke-Test im Browser: Startseite, PDP (2 ld+json), Listing, Checkout bis Zahlart.');

        return Command::SUCCESS;
    }

    private function showScope(SymfonyStyle $io, ReleaseScope $scope): void
    {
        $io->section('Testumfang (origin/release...origin/stage)');
        if ($scope->isEmpty()) {
            $io->text('Keine geänderten Dateien, kein Testlauf nötig.');

            return;
        }
        if ($scope->level() === ReleaseScope::FULL) {
            $io->text(sprintf('Volle Suite: %d Datei(en) sind mehr als Darstellung.', count($scope->triggers)));
            $io->listing(array_map(
                static fn (string $file): string => in_array($file, ReleaseScope::LIVE_SYNCED_FILES, true) ? $file . '  (anders als auf Live oder Live nicht lesbar)' : $file,
                $scope->triggers,
            ));
            if ($scope->display !== []) {
                $io->text(sprintf('Dazu %d Datei(en) nur Darstellung.', count($scope->display)));
            }

            return;
        }
        $io->text(sprintf('Schnell-Set: alle %d geänderten Datei(en) sind nur Darstellung.', count($scope->display)));
        $io->listing(array_map(
            static fn (string $file, string $reason): string => sprintf('%s  (%s)', $file, $reason),
            array_keys($scope->display),
            $scope->display,
        ));
    }

    /** Lässt den passenden e2e-Lauf gegen Stage laufen. false bei Rot oder fehlender Konfiguration. */
    private function releaseTests(SymfonyStyle $io, Runner $runner, App $shop, ReleaseScope $scope, bool $testsDone): bool
    {
        if ($scope->isEmpty()) {
            return true;
        }
        $label = $scope->level() === ReleaseScope::FULL ? 'volle Suite' : 'Schnell-Set';
        try {
            $command = $shop->e2eCommand($scope->level());
            $e2eRepo = $shop->e2eRepo();
        } catch (\RuntimeException $e) {
            $this->failure($io, $e->getMessage());

            return false;
        }
        if ($testsDone) {
            $io->note(sprintf('--tests-done: %s (%s) gilt als schon grün gelaufen, kein Testlauf.', $label, $command));

            return true;
        }
        $io->section(sprintf('e2e gegen Stage: %s (%s in %s)', $label, $command, $e2eRepo));
        $rc = $runner->local($command, $e2eRepo, [], true);
        if ($rc !== 0) {
            $this->failure($io, sprintf('e2e %s ist rot (Code %d). Nichts gepusht, Live unverändert.', $label, $rc));

            return false;
        }
        $io->text(sprintf('e2e %s grün.', $label));

        return true;
    }

    /** Version aus custom/plugins/$plugin/composer.json auf $ref, geprüft gegen die Kopfzeile des CHANGELOG. */
    private function versionCheck(SymfonyStyle $io, Runner $runner, string $repo, string $ref, string $plugin): ?string
    {
        try {
            $composer = $runner->capture(sprintf('git show %s:custom/plugins/%s/composer.json', $ref, $plugin), $repo);
            $changelog = $runner->capture(sprintf('git show %s:custom/plugins/%s/CHANGELOG.md', $ref, $plugin), $repo);
        } catch (ShellException $e) {
            $this->failure($io, $e->getMessage());

            return null;
        }
        $version = (string) (json_decode($composer, true)['version'] ?? '');
        preg_match('/^#\s*([0-9]+\.[0-9]+\.[0-9]+)/m', $changelog, $m);
        $changelogVersion = $m[1] ?? '';
        if ($version === '' || $changelogVersion === '') {
            $this->failure($io, $plugin . '-Version oder CHANGELOG-Kopfzeile nicht lesbar.');

            return null;
        }
        if ($version !== $changelogVersion) {
            $this->failure($io, sprintf('%s: composer.json sagt %s, der CHANGELOG-Kopf %s. Vor dem Release die Version in composer.json hochsetzen und auf stage bringen.', $plugin, $version, $changelogVersion));

            return null;
        }

        return $version;
    }

    /** Nur ein Hinweis: Das Plugin hat sich seit dem letzten Release geändert, die Version aber nicht. */
    private function warnAboutUnchangedVersion(SymfonyStyle $io, Runner $runner, string $repo, string $plugin, string $version): void
    {
        $path = 'custom/plugins/' . $plugin;
        $released = json_decode((string) $runner->tryCapture(sprintf('git show origin/release:%s/composer.json', $path), $repo), true)['version'] ?? null;
        $changed = trim((string) $runner->tryCapture(sprintf('git diff --name-only origin/release...origin/stage -- %s', $path), $repo));
        if ($released === $version && $changed !== '') {
            $io->warning(sprintf('%s hat Änderungen, steht aber noch auf der Version von Live (%s). CHANGELOG-Kopf und composer.json hochsetzen.', $plugin, $version));
        }
    }
}
