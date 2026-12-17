<?php declare(strict_types=1);

namespace Essmann\DevOps\Shell;

/**
 * Testumfang eines Shop-Releases, abgeleitet aus den geänderten Dateien (Entscheidung Olli, 14.12.2026):
 * nur Darstellung -> Schnell-Set gegen Stage, alles andere -> volle Suite gegen Stage.
 *
 * Die Muster stehen nur hier. Eine Datei gilt als Darstellung, wenn sie einem Muster aus DISPLAY entspricht und
 * keinem aus NEVER_DISPLAY. Die composer.json von ShopPlugin und Theme zählt nur dann als Darstellung, wenn sich im Diff
 * ausschließlich das Feld "version" ändert (Versionssprung beim Release). composer.json und composer.lock im Root
 * zählen als Darstellung, wenn ihr Stand auf $head dem auf Live gleicht (Abgleich mit Live, etwa durch `ops weekly`):
 * dann ist für Live nichts neu. Verglichen wird inhaltlich, siehe sameAsLive().
 */
final readonly class ReleaseScope
{
    public const QUICK = 'quick';
    public const FULL = 'full';

    /** Darstellung: regulärer Ausdruck (auf den Pfad relativ zum Repo-Root) => Beschreibung. */
    public const DISPLAY = [
        '#\.s?css$#' => 'Stylesheet (*.scss, *.css)',
        '#^custom/plugins/[^/]+/src/Resources/views/.+\.twig$#' => 'Storefront-Template (Resources/views/**/*.twig)',
        '#^custom/plugins/[^/]+/src/Resources/snippet/.+\.json$#' => 'Storefront-Snippet (Resources/snippet/**/*.json)',
        '#\.md$#' => 'Markdown (*.md, auch CHANGELOG.md)',
    ];

    /** Geht vor DISPLAY: Administration ist nie nur Darstellung, auch nicht ihr SCSS. */
    public const NEVER_DISPLAY = [
        '#/Resources/app/administration/#' => 'Administration',
        '#/Resources/public/administration/#' => 'Administration (Build)',
    ];

    /** Zählen als Darstellung, wenn im Diff nur die Zeile mit "version" wechselt. */
    public const VERSION_FILES = ['custom/plugins/ShopPlugin/composer.json', 'custom/plugins/EssmannTheme/composer.json'];

    /** Zählen als Darstellung, wenn ihr Inhalt dem auf Live gleicht (Pfad relativ zum Repo- und Live-Root). */
    public const LIVE_SYNCED_FILES = ['composer.json', 'composer.lock'];

    /**
     * @param array<string, string> $display Dateien, die nur die Darstellung betreffen => Grund
     * @param list<string> $triggers Dateien, die die volle Suite auslösen
     */
    private function __construct(
        public array $display,
        public array $triggers,
    ) {
    }

    /**
     * Einstufung des Diffs $base...$head (Änderungen auf $head seit dem gemeinsamen Vorfahren, also das, was beim
     * Merge nach $base dazukommt) im Repo $repo.
     *
     * @param (callable(string): ?string)|null $liveFile liefert den Inhalt einer Datei auf Live, null wenn nicht lesbar;
     *                                                    ohne Callback lösen LIVE_SYNCED_FILES immer die volle Suite aus
     */
    public static function fromGit(Runner $runner, string $repo, string $base, string $head, ?callable $liveFile = null): self
    {
        $range = escapeshellarg($base . '...' . $head);
        $files = array_values(array_filter(explode("\n", trim($runner->capture('git diff --name-only ' . $range, $repo)))));
        $versionOnly = array_values(array_filter(
            array_intersect(self::VERSION_FILES, $files),
            static fn (string $file): bool => self::onlyVersionChanged($runner->capture(sprintf('git diff -U0 %s -- %s', $range, escapeshellarg($file)), $repo)),
        ));
        $sameAsLive = [];
        if ($liveFile !== null) {
            foreach (array_intersect(self::LIVE_SYNCED_FILES, $files) as $file) {
                $stage = $runner->tryCapture(sprintf('git show %s', escapeshellarg($head . ':' . $file)), $repo);
                $live = $liveFile($file);
                if ($stage !== null && $live !== null && self::sameAsLive($file, $stage, $live)) {
                    $sameAsLive[] = $file;
                }
            }
        }

        return self::classify($files, $versionOnly, $sameAsLive);
    }

    /**
     * @param list<string> $files
     * @param list<string> $versionOnly Dateien aus VERSION_FILES, in denen nur das Versionsfeld wechselt
     * @param list<string> $sameAsLive Dateien aus LIVE_SYNCED_FILES, deren Stand dem auf Live gleicht
     */
    public static function classify(array $files, array $versionOnly = [], array $sameAsLive = []): self
    {
        $display = [];
        $triggers = [];
        foreach ($files as $file) {
            $reason = in_array($file, self::LIVE_SYNCED_FILES, true)
                ? (in_array($file, $sameAsLive, true) ? 'gleicher Stand wie auf Live' : null)
                : self::displayReason($file, $versionOnly);
            if ($reason !== null) {
                $display[$file] = $reason;
            } else {
                $triggers[] = $file;
            }
        }

        return new self($display, $triggers);
    }

    /** Ein `git diff -U0` einer composer.json: wechseln nur Zeilen mit "version"? */
    public static function onlyVersionChanged(string $diff): bool
    {
        $changed = array_filter(
            explode("\n", $diff),
            static fn (string $line): bool => preg_match('/^[+-](?![+-]{2} )/', $line) === 1,
        );

        return $changed !== []
            && array_filter($changed, static fn (string $line): bool => preg_match('/^[+-]\s*"version"\s*:\s*"[^"]*",?\s*$/', $line) !== 1) === [];
    }

    /**
     * Inhaltlicher Vergleich mit Live. composer.lock: dieselben Pakete (packages und packages-dev) in derselben Version
     * und mit derselben Referenz; content-hash und Reihenfolge zählen nicht (ddev schreibt mit einem anderen Composer
     * einen anderen content-hash). composer.json: dieselbe Struktur nach json_decode, Formatierung zählt nicht.
     * Nicht lesbares JSON gilt als verschieden.
     */
    public static function sameAsLive(string $file, string $stage, string $live): bool
    {
        $a = json_decode($stage, true);
        $b = json_decode($live, true);
        if (!is_array($a) || !is_array($b)) {
            return false;
        }
        if (basename($file) !== 'composer.lock') {
            return $a == $b;
        }
        $packages = static function (array $lock): array {
            $list = [];
            foreach (['packages', 'packages-dev'] as $section) {
                foreach ($lock[$section] ?? [] as $package) {
                    $list[$section . ':' . ($package['name'] ?? '?')] = ($package['version'] ?? '?') . '@'
                        . ($package['dist']['reference'] ?? $package['source']['reference'] ?? '');
                }
            }
            ksort($list);

            return $list;
        };

        return $packages($a) !== [] && $packages($a) === $packages($b);
    }

    public function level(): string
    {
        return $this->triggers === [] ? self::QUICK : self::FULL;
    }

    public function isEmpty(): bool
    {
        return $this->display === [] && $this->triggers === [];
    }

    /**
     * Warum die Datei nur Darstellung ist, oder null, wenn sie die volle Suite auslöst.
     *
     * @param list<string> $versionOnly
     */
    private static function displayReason(string $file, array $versionOnly): ?string
    {
        if (in_array($file, self::VERSION_FILES, true)) {
            return in_array($file, $versionOnly, true) ? 'nur das Versionsfeld' : null;
        }
        foreach (array_keys(self::NEVER_DISPLAY) as $pattern) {
            if (preg_match($pattern, $file) === 1) {
                return null;
            }
        }
        foreach (self::DISPLAY as $pattern => $reason) {
            if (preg_match($pattern, $file) === 1) {
                return $reason;
            }
        }

        return null;
    }
}
