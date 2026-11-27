<?php declare(strict_types=1);

namespace Essmann\DevOps\Config;

final readonly class App
{
    /**
     * @param array<string, Environment> $environments
     * @param array<string, mixed> $smoke
     * @param string|null $backupDir zentraler Sicherungsordner auf dem Mac
     * @param int $backupKeep so viele Sicherungen bleiben je Unterordner stehen
     */
    public function __construct(
        public string $name,
        public string $label,
        public string $repo,
        public array $environments,
        public array $smoke = [],
        public ?string $backupDir = null,
        public int $backupKeep = 3,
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
