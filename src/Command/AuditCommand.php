<?php declare(strict_types=1);

namespace Essmann\DevOps\Command;

use Essmann\DevOps\Config\Environment;
use Essmann\DevOps\Shell\Runner;
use Symfony\Component\Console\Attribute\AsCommand;
use Symfony\Component\Console\Command\Command;
use Symfony\Component\Console\Input\InputInterface;
use Symfony\Component\Console\Output\OutputInterface;
use Symfony\Component\Console\Style\SymfonyStyle;

/**
 * Sicherheitshinweise (composer audit) für den Composer-Stand, der wirklich läuft: composer.json und composer.lock werden
 * lesend vom Zielsystem geholt und auf dem Mac mit `composer audit --locked` geprüft. Anlass 18.12.2026: FroshTools
 * meldete auf Live 52 Hinweise, ESSY und PIM hatten dieselben Symfony-Lücken, das zeigte dort niemand an.
 */
#[AsCommand(
    name: 'audit',
    description: 'Sicherheitshinweise (composer audit) für Shop Live, ESSY prod und PIM prod, liest nur',
)]
final class AuditCommand extends OpsCommand
{
    public const FOUND = 3;

    /**
     * Was geprüft wird: App, Umgebung, mit Dev-Paketen. Shop Live installiert bisher mit Dev-Paketen
     * (composer-push.sh), ESSY und PIM deployen mit --no-dev.
     */
    private const TARGETS = [
        ['shop', 'live', true],
        ['essy', 'prod', false],
        ['pim', 'prod', false],
    ];

    protected function configure(): void
    {
        $this->setHelp(<<<'HELP'
Holt composer.json und composer.lock von Shop Live, ESSY prod und PIM prod und prüft sie auf dem Mac mit
`composer audit --locked` gegen die Packagist-Datenbank. Ändert nirgends etwas.

Rückgabe: 0 ohne Hinweise, 3 mit Hinweisen, 1 wenn ein Ziel nicht geprüft werden konnte.

  ops audit
HELP);
    }

    protected function execute(InputInterface $input, OutputInterface $output): int
    {
        $io = new SymfonyStyle($input, $output);
        $io->title('Sicherheitshinweise (composer audit)');
        $runner = $this->runner($output);

        $rows = [];
        $found = false;
        $broken = false;
        foreach (self::TARGETS as [$appName, $envName, $withDev]) {
            $env = $this->environments->app($appName)->environment($envName);
            $label = $this->environments->app($appName)->label . ' ' . $envName;
            try {
                $result = $this->auditEnvironment($runner, $env, $withDev);
            } catch (\Throwable $e) {
                $rows[] = [$label, 'nicht geprüft', trim(strtok($e->getMessage(), "\n") ?: '')];
                $broken = true;

                continue;
            }
            if ($result['count'] === 0) {
                $rows[] = [$label, 'keine', ''];

                continue;
            }
            $found = true;
            $rows[] = [
                $label,
                sprintf('%d %s in %d %s (höchste: %s)', $result['count'], $result['count'] === 1 ? 'Hinweis' : 'Hinweise', count($result['packages']), count($result['packages']) === 1 ? 'Paket' : 'Paketen', $result['severity']),
                implode(', ', $result['packages']),
            ];
        }

        $io->table(['Anwendung', 'Hinweise', 'Pakete'], $rows);
        if ($broken) {
            $io->error('Mindestens ein Ziel ließ sich nicht prüfen, siehe Tabelle.');

            return Command::FAILURE;
        }
        if ($found) {
            $io->warning('Sicherheitshinweise gefunden: betroffene Pakete heben (Shop: Core-Update-Ablauf in DEPLOYMENT.md, ESSY und PIM im jeweiligen Repo).');

            return self::FOUND;
        }
        $io->success('Keine Sicherheitshinweise.');

        return Command::SUCCESS;
    }

    /**
     * @return array{count: int, packages: list<string>, severity: string}
     */
    private function auditEnvironment(Runner $runner, Environment $env, bool $withDev): array
    {
        $dir = sys_get_temp_dir() . '/essmann-ops-audit-' . str_replace('/', '-', $env->id()) . '-' . getmypid();
        if (!is_dir($dir) && !mkdir($dir, 0700, true)) {
            throw new \RuntimeException('Arbeitsordner ' . $dir . ' ließ sich nicht anlegen.');
        }
        try {
            foreach (['composer.json', 'composer.lock'] as $file) {
                $content = $runner->captureOn($env, 'cat ' . escapeshellarg(rtrim($env->root, '/') . '/' . $file), 120);
                if (trim($content) === '' || file_put_contents($dir . '/' . $file, $content) === false) {
                    throw new \RuntimeException($file . ' von ' . $env->id() . ' ist leer oder ließ sich nicht speichern.');
                }
            }
            // composer audit endet mit Code 1, wenn es Hinweise gibt; ausgewertet wird das JSON, darum `|| true`.
            $json = $runner->capture(
                'composer audit --locked --format=json --abandoned=ignore --no-plugins --no-interaction' . ($withDev ? '' : ' --no-dev') . ' 2>/dev/null || true',
                $dir,
                [],
                180,
            );
        } finally {
            @unlink($dir . '/composer.json');
            @unlink($dir . '/composer.lock');
            @rmdir($dir);
        }

        $data = json_decode($json, true);
        if (!is_array($data) || !array_key_exists('advisories', $data)) {
            throw new \RuntimeException('composer audit lieferte kein lesbares Ergebnis für ' . $env->id() . '.');
        }

        return self::summarize((array) $data['advisories']);
    }

    /**
     * Zählt Hinweise je Paket; composer liefert je Paket eine Liste oder ein Objekt.
     *
     * @param array<string, mixed> $advisories
     *
     * @return array{count: int, packages: list<string>, severity: string}
     */
    public static function summarize(array $advisories): array
    {
        $order = ['low' => 1, 'medium' => 2, 'high' => 3, 'critical' => 4];
        $count = 0;
        $severity = '';
        $packages = [];
        foreach ($advisories as $package => $list) {
            $list = array_values((array) $list);
            if ($list === []) {
                continue;
            }
            $packages[] = (string) $package;
            $count += count($list);
            foreach ($list as $advisory) {
                $level = strtolower((string) ($advisory['severity'] ?? ''));
                if (($order[$level] ?? 0) > ($order[$severity] ?? 0)) {
                    $severity = $level;
                }
            }
        }
        sort($packages);

        return ['count' => $count, 'packages' => $packages, 'severity' => $severity !== '' ? $severity : 'unbekannt'];
    }
}
