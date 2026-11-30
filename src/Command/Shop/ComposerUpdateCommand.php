<?php declare(strict_types=1);

namespace Essmann\DevOps\Command\Shop;

use Essmann\DevOps\Command\OpsCommand;
use Essmann\DevOps\Config\Environment;
use Essmann\DevOps\Shell\Runner;
use Symfony\Component\Console\Attribute\AsCommand;
use Symfony\Component\Console\Command\Command;
use Symfony\Component\Console\Input\InputArgument;
use Symfony\Component\Console\Input\InputInterface;
use Symfony\Component\Console\Input\InputOption;
use Symfony\Component\Console\Output\OutputInterface;
use Symfony\Component\Console\Style\SymfonyStyle;

#[AsCommand(
    name: 'shop:composer:update',
    description: 'composer update direkt auf Live mit Live-DB-Backup, Migrationen, Plugin-Updates, Cache-Kette, Opcache und Smoke-Test',
)]
final class ComposerUpdateCommand extends OpsCommand
{
    /** Exit-Code von composer-push.sh im Modus update: keine Paket-Updates, nichts geändert. */
    public const NOTHING_TO_DO = 3;

    protected function configure(): void
    {
        $this
            ->addArgument('target', InputArgument::REQUIRED, 'live')
            ->addOption('dry-run', null, InputOption::VALUE_NONE, 'Nur zeigen, welche Pakete sich ändern würden')
            ->addOption('yes', 'y', InputOption::VALUE_NONE, 'Ohne Rückfrage einspielen (für ops weekly)')
            ->addOption('skip-backup', null, InputOption::VALUE_NONE, 'Kein Live-DB-Backup vorab (nicht empfohlen)')
            ->setHelp(<<<'HELP'
Ersetzt das `composer u` von Hand auf Live (Montags-Routine, Auftrag des Users 30.11.2026). Ablauf:

  1. composer update --dry-run auf Live: welche Pakete sich ändern. Keine Updates: fertig, nichts passiert.
  2. Rückfrage (entfällt mit --yes), Live-DB-Backup nach ~/Backups/essmann-shop/db/.
  3. Auf Live: alten Composer-Stand sichern, composer update (Dev-Pakete wie bisher installiert, --no-scripts),
     plugin:refresh, cache:clear, Core-Migrationen, plugin:update:all, assets:install, theme:compile,
     cache:clear, Redis-Pools, Opcache-Reset, Pools, Smoke-Test.
     Scheitert composer update, wird der alte Stand wieder installiert.

Danach haben Stage und ddev einen älteren Stand: ops shop:plugins:sync stage|ddev (oder gleich ops weekly).
Core-Updates (neue Shopware-Version) laufen weiter über ddev, Stage, Live mit ops shop:composer:push.

  ops shop:composer:update live --dry-run
  ops shop:composer:update live
HELP);
    }

    protected function execute(InputInterface $input, OutputInterface $output): int
    {
        $io = new SymfonyStyle($input, $output);
        if ($input->getArgument('target') !== 'live') {
            return $this->failure($io, 'Ziel muss live sein. Stage und ddev ziehen den Stand danach mit ops shop:plugins:sync nach.');
        }
        $dryRun = (bool) $input->getOption('dry-run');
        $shop = $this->environments->app('shop');
        $env = $shop->environment('live');
        $runner = $this->runner($output);

        $io->title('composer update auf Live' . ($dryRun ? ' (Trockenlauf)' : ''));
        $rc = $this->runUpdate($runner, $env, $shop->smoke, true);
        if ($rc === self::NOTHING_TO_DO) {
            $io->success('Keine Paket-Updates auf Live, nichts geändert.');

            return self::NOTHING_TO_DO;
        }
        if ($rc !== 0) {
            return $this->failure($io, 'Trockenlauf auf Live fehlgeschlagen, nichts geändert.');
        }
        if ($dryRun) {
            return Command::SUCCESS;
        }
        if (!$input->getOption('yes') && !$io->confirm('Diese Updates auf LIVE einspielen?', false)) {
            $io->text('Abgebrochen, nichts passiert.');

            return Command::SUCCESS;
        }
        if (!$input->getOption('skip-backup')) {
            $io->section(sprintf('Live-DB-Backup (bleibt auf Live, Kopie nach %s, dort die neuesten %d)', $shop->localBackupDir('db'), $shop->backupKeep));
            if ($runner->script($shop->environment('ddev'), 'shop/live-db-backup.sh', ['LOCAL_DIR' => $shop->localBackupDir('db'), 'KEEP' => (string) $shop->backupKeep], [], false) !== 0) {
                return $this->failure($io, 'Live-DB-Backup fehlgeschlagen, nichts geändert.');
            }
        }

        $rc = $this->runUpdate($runner, $env, $shop->smoke, false);
        if ($rc === self::NOTHING_TO_DO) {
            $io->success('Zwischen Trockenlauf und Lauf sind die Updates verschwunden, nichts geändert.');

            return self::NOTHING_TO_DO;
        }
        if ($rc === 2) {
            $io->warning('Updates eingespielt, aber der Smoke-Test hat Befunde. Bitte die Seite prüfen, Rückweg siehe Ausgabe.');

            return Command::FAILURE;
        }
        if ($rc !== 0) {
            return $this->failure($io, sprintf('Abgebrochen mit Code %d, siehe Ausgabe. Scheitert composer update, ist der alte Stand wieder installiert.', $rc));
        }
        $io->success('Live ist aktualisiert. Stage und ddev nachziehen: ops shop:plugins:sync stage und ddev.');

        return Command::SUCCESS;
    }

    /** @param array<string, mixed> $smoke */
    private function runUpdate(Runner $runner, Environment $env, array $smoke, bool $dryRun): int
    {
        return $runner->script($env, 'shop/composer-push.sh', $this->scriptEnv($env) + [
            'MODE' => 'update',
            'DRY_RUN' => $dryRun ? '1' : '0',
            'OPCACHE' => $env->name === 'stage' ? 'clear_cache' : 'temp_file',
            'SMOKE_LISTING_PATH' => (string) ($smoke['listing_path'] ?? '/'),
        ], [], false);
    }
}
