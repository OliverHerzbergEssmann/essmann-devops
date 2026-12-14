<?php declare(strict_types=1);

namespace Essmann\DevOps\Config;

final readonly class App
{
    /**
     * @param array<string, Environment> $environments
     * @param array<string, mixed> $smoke
     * @param string|null $backupDir zentraler Sicherungsordner auf dem Mac
     * @param int $backupKeep so viele Sicherungen bleiben je Unterordner stehen
     * @param array<string, string> $e2e Cypress-Suite vor dem Live-Deploy: repo, quick, full
     */
    public function __construct(
        public string $name,
        public string $label,
        public string $repo,
        public array $environments,
        public array $smoke = [],
        public ?string $backupDir = null,
        public int $backupKeep = 3,
        public array $e2e = [],
    ) {
    }

    /**
     * Unterordner des zentralen Sicherungsordners auf dem Mac, zum Beispiel "db" oder "media".
     */
    public function localBackupDir(string $kind): string
    {
        if ($this->backupDir === null) {
            throw new \RuntimeException(sprintf('Für %s ist in config/environments.yaml kein backup.dir eingetragen.', $this->name));
        }

        return rtrim(Environments::expandHome($this->backupDir), '/') . '/' . $kind;
    }

    /** Befehl für den Testlauf $level (quick oder full) aus e2e in config/environments.yaml. */
    public function e2eCommand(string $level): string
    {
        $command = $this->e2e[$level] ?? null;
        if (!is_string($command) || $command === '') {
            throw new \RuntimeException(sprintf('Für %s ist in config/environments.yaml kein e2e.%s eingetragen.', $this->name, $level));
        }

        return $command;
    }

    public function e2eRepo(): string
    {
        if (!isset($this->e2e['repo'])) {
            throw new \RuntimeException(sprintf('Für %s ist in config/environments.yaml kein e2e.repo eingetragen.', $this->name));
        }

        return Environments::expandHome($this->e2e['repo']);
    }

    public function localRepo(): string
    {
        return Environments::expandHome($this->repo);
    }

    public function environment(string $name): Environment
    {
        if (!isset($this->environments[$name])) {
            throw new \InvalidArgumentException(sprintf(
                'Unbekannte Umgebung "%s" für %s. Bekannt: %s',
                $name,
                $this->name,
                implode(', ', array_keys($this->environments)),
            ));
        }

        return $this->environments[$name];
    }
}
