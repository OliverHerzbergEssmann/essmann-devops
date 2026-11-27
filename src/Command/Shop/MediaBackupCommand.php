<?php declare(strict_types=1);

namespace Essmann\DevOps\Command\Shop;

use Essmann\DevOps\Command\OpsCommand;
use Symfony\Component\Console\Attribute\AsCommand;
use Symfony\Component\Console\Command\Command;
use Symfony\Component\Console\Input\InputInterface;
use Symfony\Component\Console\Input\InputOption;
use Symfony\Component\Console\Output\OutputInterface;
use Symfony\Component\Console\Style\SymfonyStyle;

#[AsCommand(
    name: 'shop:media:backup',
    description: 'Alle Bilder des Live-Shops (public/media und public/thumbnail) auf den Mac sichern, die neuesten Sicherungen bleiben',
)]
final class MediaBackupCommand extends OpsCommand
{
    protected function configure(): void
    {
        $this
            ->addOption('no-thumbnails', null, InputOption::VALUE_NONE, 'Nur public/media sichern (Thumbnails lassen sich aus den Originalen neu erzeugen)')
            ->addOption('keep', null, InputOption::VALUE_REQUIRED, 'So viele Sicherungen bleiben stehen (Vorgabe: backup.keep aus config/environments.yaml)')
            ->addOption('dry-run', null, InputOption::VALUE_NONE, 'Nur zeigen, was geladen und welche alte Sicherung gelöscht würde')
            ->setHelp(<<<'HELP'
Sichert public/media (Originale, auch PDFs) und public/thumbnail von Live in den zentralen Sicherungsordner
auf dem Mac (backup.dir aus config/environments.yaml, Unterordner media/). Auf Live wird nur gelesen.

Jede Sicherung ist ein vollständiger Ordner mit Zeitstempel. Dateien, die sich seit der vorigen Sicherung nicht
geändert haben, werden nicht neu geladen, sondern als Hardlink abgelegt: drei Sicherungen brauchen etwa den Platz
von einer plus die Änderungen. Nach einem vollständigen Lauf bleiben die neuesten --keep Sicherungen, ältere
werden gelöscht. Ein abgebrochener Lauf wird beim nächsten Aufruf fortgesetzt.

Nicht enthalten: files/ (private Dateien) und die Datenbank. Der Befehl läuft nur auf Zuruf, kein Deploy ruft ihn auf.

  ops shop:media:backup --dry-run
  ops shop:media:backup
  ops shop:media:backup --no-thumbnails
HELP);
    }

    protected function execute(InputInterface $input, OutputInterface $output): int
    {
        $io = new SymfonyStyle($input, $output);
        $shop = $this->environments->app('shop');
        $live = $shop->environment('live');

        $keep = (string) ($input->getOption('keep') ?? $shop->backupKeep);
        if (!ctype_digit($keep) || (int) $keep < 1) {
            return $this->failure($io, '--keep muss eine ganze Zahl ab 1 sein.');
        }

        $target = $shop->localBackupDir('media');
        $dryRun = (bool) $input->getOption('dry-run');

        $io->title(sprintf('Bilder von Live sichern nach %s%s', $target, $dryRun ? ' (Trockenlauf)' : ''));

        // Das Skript läuft auf dem Mac und holt die Dateien per rsync über den SSH-Alias von Live.
        $rc = $this->runner($output)->script($shop->environment('ddev'), 'shop/media-backup.sh', [
            'SSH_ALIAS' => (string) $live->ssh,
            'REMOTE_ROOT' => $live->root,
            'BACKUP_DIR' => $target,
            'DIRS' => $input->getOption('no-thumbnails') ? 'media' : 'media thumbnail',
            'KEEP' => $keep,
            'DRY_RUN' => $dryRun ? '1' : '0',
        ], [], false);

        if ($rc !== 0) {
            return $this->failure($io, sprintf('Sicherung ist mit Code %d abgebrochen. Was schon geladen ist, liegt in %s/.partial; ein neuer Aufruf setzt dort fort.', $rc, $target));
        }

        return Command::SUCCESS;
    }
}
