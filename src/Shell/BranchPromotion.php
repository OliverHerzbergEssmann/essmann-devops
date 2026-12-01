<?php declare(strict_types=1);

namespace Essmann\DevOps\Shell;

use Symfony\Component\Console\Style\SymfonyStyle;

/**
 * Bringt einen Stand von origin auf einen anderen Branch auf origin (main -> stage, stage -> release), ohne den
 * Arbeitsbaum des Repos anzufassen: Fast-Forward per Push, sonst Merge in einem eigenen Worktree. Quelle ist immer ein
 * Ref auf origin (z. B. origin/main), nie der lokale Branch, der ungepushte Commits haben oder zurückliegen kann.
 */
final class BranchPromotion
{
    public function __construct(
        private readonly Runner $runner,
        private readonly string $repo,
    ) {
    }

    /** Anzahl der Commits (mit Merges) auf $from, die origin/$to noch nicht hat. */
    public function behindCount(string $from, string $to): int
    {
        return (int) trim($this->runner->capture(sprintf('git rev-list --count origin/%s..%s', $to, $from), $this->repo));
    }

    /** Commits ohne Merges, die mitgehen (Anzeige). */
    public function pending(string $from, string $to): string
    {
        return trim($this->runner->capture(sprintf('git log --no-merges --oneline origin/%s..%s', $to, $from), $this->repo));
    }

    /** Commits auf dem lokalen Branch, die nicht auf origin liegen und deshalb nicht mitgehen. Leer, wenn der Branch lokal fehlt. */
    public function localOnly(string $branch): string
    {
        return trim((string) $this->runner->tryCapture(
            sprintf('git rev-parse --verify --quiet refs/heads/%1$s >/dev/null && git log --no-merges --oneline origin/%1$s..refs/heads/%1$s', $branch),
            $this->repo,
        ));
    }

    /** $from (Ref auf origin) nach origin/$to bringen. Liefert 0 bei Erfolg. */
    public function promote(SymfonyStyle $io, string $from, string $to): int
    {
        $isAncestor = $this->runner->tryCapture(sprintf('git merge-base --is-ancestor origin/%s %s && echo yes', $to, $from), $this->repo);
        if (trim((string) $isAncestor) === 'yes') {
            $io->text(sprintf('%s -> %s ist ein Fast-Forward, kein Checkout nötig.', $from, $to));
            if ($this->runner->local(sprintf('git push origin %s:refs/heads/%s', $from, $to), $this->repo, [], true) !== 0) {
                $io->error('Push abgebrochen oder fehlgeschlagen.');

                return 1;
            }
            $this->syncLocalBranch($io, $to);

            return 0;
        }

        $io->text(sprintf('%s -> %s braucht einen Merge, er läuft in einem eigenen Worktree.', $from, $to));
        $worktree = sys_get_temp_dir() . '/essmann-ops-' . $to . '-' . getmypid();
        if ($this->runner->local(sprintf('git worktree add --quiet --detach %s origin/%s', escapeshellarg($worktree), $to), $this->repo) !== 0) {
            $io->error(sprintf('Worktree für %s ließ sich nicht anlegen.', $to));

            return 1;
        }
        try {
            $message = sprintf('merge: %s into %s', preg_replace('#^origin/#', '', $from), $to);
            if ($this->runner->local(sprintf('git merge --no-edit -m %s %s', escapeshellarg($message), $from), $worktree) !== 0) {
                $io->error(sprintf('Merge %s -> %s fehlgeschlagen (Konflikt?). Nichts gepusht, bitte von Hand mergen.', $from, $to));

                return 1;
            }
            if ($this->runner->local(sprintf('git push origin HEAD:refs/heads/%s', $to), $worktree, [], true) !== 0) {
                $io->error('Push abgebrochen oder fehlgeschlagen.');

                return 1;
            }
        } finally {
            $this->runner->local('git worktree remove --force ' . escapeshellarg($worktree), $this->repo);
        }
        $this->syncLocalBranch($io, $to);

        return 0;
    }

    /** Lokalen Branch auf origin nachziehen, wenn er nirgends ausgecheckt ist; sonst nur Hinweis. */
    private function syncLocalBranch(SymfonyStyle $io, string $branch): void
    {
        if ($this->runner->tryCapture(sprintf('git branch -f %1$s origin/%1$s', $branch), $this->repo) === null) {
            $io->text(sprintf('Lokaler Branch %s ist ausgecheckt und bleibt, wie er ist (git pull dort selbst).', $branch));
        }
    }
}
