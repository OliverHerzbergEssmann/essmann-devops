<?php declare(strict_types=1);

namespace Essmann\DevOps\Config;

/**
 * Zugang zu KERNs SFTP-Server, gelesen aus der .env.local von ESSY auf dem Mac (ESSY_KERN_SFTP_*).
 * ops hält selbst keine Geheimnisse: die Werte bleiben dort, wo ESSY sie ohnehin braucht.
 * Fehlermeldungen nennen nur Namen, nie Werte.
 */
final readonly class KernSftpAccess
{
    private const PREFIX = 'ESSY_KERN_SFTP_';

    public function __construct(
        public string $host,
        public string $port,
        public string $user,
        public string $password,
        public string $hostKeys,
        public string $source,
    ) {
    }

    public static function fromEnvFile(string $path): self
    {
        if (!is_file($path) || !is_readable($path)) {
            throw new \RuntimeException(sprintf('Die Datei %s fehlt oder ist nicht lesbar.', $path));
        }
        $values = [];
        foreach (file($path, FILE_IGNORE_NEW_LINES) ?: [] as $line) {
            if (!preg_match('/^\s*(?:export\s+)?(' . self::PREFIX . '[A-Z_]+)\s*=(.*)$/', $line, $m)) {
                continue;
            }
            // Die letzte Zeile gewinnt, wie bei Symfony Dotenv
            $values[$m[1]] = self::value($m[1], $m[2], $path);
        }

        $get = static function (string $name, bool $required) use ($values, $path): string {
            $value = $values[self::PREFIX . $name] ?? '';
            if ($required && $value === '') {
                throw new \RuntimeException(sprintf('%s%s ist in %s nicht gesetzt.', self::PREFIX, $name, $path));
            }

            return $value;
        };

        $port = $get('PORT', false) ?: '22';
        if (!ctype_digit($port)) {
            throw new \RuntimeException(sprintf('%sPORT in %s ist keine Zahl.', self::PREFIX, $path));
        }

        return new self($get('HOST', true), $port, $get('USER', true), $get('PASSWORD', true), $get('HOST_KEY', true), $path);
    }

    /**
     * Umgebungsvariablen für scripts/essy/kern-sftp.sh. Sie gehen als Umgebung an den Prozess, nie in die Befehlszeile.
     *
     * @return array<string, string>
     */
    public function scriptEnv(): array
    {
        return [
            'KERN_HOST' => $this->host,
            'KERN_PORT' => $this->port,
            'KERN_USER' => $this->user,
            'KERN_PASSWORD' => $this->password,
            'KERN_HOST_KEYS' => $this->hostKeys,
        ];
    }

    /**
     * Wert wie Symfony Dotenv lesen, soweit es hier vorkommt: '…' wörtlich, "…" mit \" und \\, sonst bis zu einem
     * Kommentar. Ein $ außerhalb von '…' würde Dotenv als Variable auflösen; statt zu raten, bricht das hier ab.
     */
    private static function value(string $name, string $raw, string $path): string
    {
        $raw = trim($raw);
        if (strlen($raw) >= 2 && $raw[0] === "'" && str_ends_with($raw, "'")) {
            return substr($raw, 1, -1);
        }
        if (strlen($raw) >= 2 && $raw[0] === '"' && str_ends_with($raw, '"')) {
            $value = strtr(substr($raw, 1, -1), ['\\"' => '"', '\\\\' => '\\']);
        } else {
            $value = trim((string) preg_replace('/\s+#.*$/', '', $raw));
        }
        if (str_contains($value, '$')) {
            throw new \RuntimeException(sprintf('%s in %s enthält ein $ ohne einfache Anführungszeichen; Symfony würde es als Variable lesen. Den Wert in \'…\' setzen.', $name, $path));
        }

        return $value;
    }
}
