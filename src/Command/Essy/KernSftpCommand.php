<?php declare(strict_types=1);

namespace Essmann\DevOps\Command\Essy;

use Essmann\DevOps\Command\OpsCommand;
use Essmann\DevOps\Config\KernSftpAccess;
use Symfony\Component\Console\Attribute\AsCommand;
use Symfony\Component\Console\Command\Command;
use Symfony\Component\Console\Input\InputArgument;
use Symfony\Component\Console\Input\InputInterface;
use Symfony\Component\Console\Input\InputOption;
use Symfony\Component\Console\Output\OutputInterface;
use Symfony\Component\Console\Style\SymfonyStyle;

#[AsCommand(
    name: 'essy:kern:sftp',
    description: 'An KERNs SFTP-Server anmelden, ohne etwas einzugeben (Zugang aus ESSYs .env.local)',
)]
final class KernSftpCommand extends OpsCommand
{
    protected function configure(): void
    {
        $this
            ->addArgument('dir', InputArgument::OPTIONAL, 'Ordner auf KERNs Server, in dem die Sitzung beginnt (zum Beispiel IN)')
            ->addOption('env-file', null, InputOption::VALUE_REQUIRED, 'Andere Datei mit ESSY_KERN_SFTP_* (Vorgabe: .env.local im ESSY-Repo)')
            ->setHelp(<<<'HELP'
Öffnet eine sftp-Sitzung bei KERN. Host, Port, Benutzer, Passwort und Fingerabdruck des Server-Schlüssels
kommen aus ESSY_KERN_SFTP_* in der .env.local des ESSY-Repos auf dem Mac. Das Passwort geht über SSH_ASKPASS an
ssh, nie über die Befehlszeile. Angemeldet wird nur, wenn der Server einen Schlüssel mit einem der Fingerabdrücke
aus ESSY_KERN_SFTP_HOST_KEY vorlegt. Eigene SSH-Schlüssel werden KERN nicht angeboten.

In der Sitzung gelten die sftp-Befehle (ls, cd, get, lcd, bye). Auf KERNs Server nichts löschen oder verschieben:
ESSY liest dort, KERN räumt selbst auf.

  ops essy:kern:sftp
  ops essy:kern:sftp IN
HELP);
    }

    protected function execute(InputInterface $input, OutputInterface $output): int
    {
        $io = new SymfonyStyle($input, $output);
        try {
            $access = KernSftpAccess::fromEnvFile($this->envFile($input));
        } catch (\RuntimeException $e) {
            return $this->failure($io, $e->getMessage());
        }

        $io->text(sprintf('KERN SFTP, Zugang aus %s. Beenden mit bye.', $access->source));
        $command = 'bash ' . escapeshellarg(self::script()) . ' login';
        $dir = (string) $input->getArgument('dir');
        if ($dir !== '') {
            $command .= ' ' . escapeshellarg($dir);
        }

        return $this->runner($output)->local($command, null, $access->scriptEnv(), true) === 0 ? Command::SUCCESS : Command::FAILURE;
    }

    private function envFile(InputInterface $input): string
    {
        return (string) ($input->getOption('env-file') ?? $this->environments->app('essy')->localRepo() . '/.env.local');
    }

    public static function script(): string
    {
        return dirname(__DIR__, 3) . '/scripts/essy/kern-sftp.sh';
    }
}
