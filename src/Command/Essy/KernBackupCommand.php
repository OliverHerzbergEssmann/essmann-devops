<?php declare(strict_types=1);

namespace Essmann\DevOps\Command\Essy;

use Essmann\DevOps\Command\OpsCommand;
use Essmann\DevOps\Config\KernSftpAccess;
use Symfony\Component\Console\Attribute\AsCommand;
use Symfony\Component\Console\Command\Command;
use Symfony\Component\Console\Input\InputInterface;
use Symfony\Component\Console\Input\InputOption;
use Symfony\Component\Console\Output\OutputInterface;
use Symfony\Component\Console\Style\SymfonyStyle;

#[AsCommand(
    name: 'essy:kern:backup',
    description: 'Alle Dateien von KERNs SFTP-Server auf den Mac sichern (liest dort nur)',
)]
final class KernBackupCommand extends OpsCommand
{
    protected function configure(): void
    {
        $this
            ->addOption('env-file', null, InputOption::VALUE_REQUIRED, 'Andere Datei mit ESSY_KERN_SFTP_* (Vorgabe: .env.local im ESSY-Repo)')
            ->setHelp(<<<'HELP'
Lädt alles, was der ESSY-Benutzer auf KERNs SFTP-Server sieht (alle Ordner, rekursiv, mit Zeitstempeln), nach
~/Backups/essy/kern/<JJJJMMTT-HHMMSS>/ (backup.dir aus config/environments.yaml). Auf KERNs Server wird nur gelesen.
Zugang wie bei essy:kern:sftp aus ESSYs .env.local, ohne Eingabe.

Jede Sicherung ist ein eigener, vollständiger Ordner. Ein abgebrochener Lauf bleibt als .partial-<Zeitstempel>
liegen und zählt nicht. Alte Sicherungen werden nicht gelöscht. Die Dateien enthalten Bestell- und Kundendaten:
der Ordner ist nur für den eigenen Benutzer lesbar, nichts davon weitergeben.

  ops essy:kern:backup
HELP);
    }

    protected function execute(InputInterface $input, OutputInterface $output): int
    {
        $io = new SymfonyStyle($input, $output);
        $essy = $this->environments->app('essy');
        try {
            $access = KernSftpAccess::fromEnvFile((string) ($input->getOption('env-file') ?? $essy->localRepo() . '/.env.local'));
            $target = $essy->localBackupDir('kern');
        } catch (\RuntimeException $e) {
            return $this->failure($io, $e->getMessage());
        }

        $io->title('KERN SFTP sichern nach ' . $target);
        $rc = $this->runner($output)->local(
            'bash ' . escapeshellarg(KernSftpCommand::script()) . ' backup',
            null,
            $access->scriptEnv() + ['BACKUP_DIR' => $target],
        );
        if ($rc !== 0) {
            return $this->failure($io, sprintf('Sicherung ist mit Code %d abgebrochen.', $rc));
        }

        return Command::SUCCESS;
    }
}
