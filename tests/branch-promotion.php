<?php declare(strict_types=1);

// Prüft BranchPromotion gegen Wegwerf-Repos (ein Bare-Repo als origin, ein Klon als "Shop-Repo").
// Aufruf: php tests/branch-promotion.php

use Essmann\DevOps\Shell\BranchPromotion;
use Essmann\DevOps\Shell\Runner;
use Symfony\Component\Console\Input\ArrayInput;
use Symfony\Component\Console\Output\BufferedOutput;
use Symfony\Component\Console\Style\SymfonyStyle;

require dirname(__DIR__) . '/vendor/autoload.php';

$failed = 0;
function expect(string $what, string $expected, string $actual): void
{
    global $failed;
    if ($expected === $actual) {
        printf("ok    %s\n", $what);
    } else {
        printf("FEHLT %s\n      erwartet: %s\n      war:      %s\n", $what, $expected, $actual);
        $failed = 1;
    }
}
function sh(string $command, string $cwd): string
{
    $out = [];
    exec('cd ' . escapeshellarg($cwd) . ' && ' . $command . ' 2>&1', $out, $rc);
    if ($rc !== 0) {
        throw new RuntimeException("$command\n" . implode("\n", $out));
    }

    return trim(implode("\n", $out));
}
function commit(string $repo, string $file, string $message): string
{
    file_put_contents("$repo/$file", $message . "\n", FILE_APPEND);
    sh('git add ' . escapeshellarg($file) . ' && git commit -q -m ' . escapeshellarg($message), $repo);

    return sh('git rev-parse HEAD', $repo);
}

/** origin mit main, stage, release auf demselben Stand; Klon steht auf einem Feature-Branch mit offener Änderung. */
function setUp(string $tmp): array
{
    mkdir($tmp, 0777, true);
    $origin = "$tmp/origin.git";
    $repo = "$tmp/shop";
    sh('git init -q --bare -b main ' . escapeshellarg($origin), $tmp);
    sh('git clone -q ' . escapeshellarg($origin) . ' shop', $tmp);
    sh('git config user.email t@example.invalid && git config user.name test && git config commit.gpgsign false', $repo);
    commit($repo, 'a.txt', 'base');
    sh('git push -q origin main && git push -q origin main:stage main:release && git fetch -q origin', $repo);
    sh('git checkout -q -b feature/x && echo offen >> a.txt', $repo);

    return [$origin, $repo];
}

$tmp = sys_get_temp_dir() . '/essmann-ops-test-' . getmypid();
mkdir($tmp);
register_shutdown_function(fn () => exec('rm -rf ' . escapeshellarg($tmp)));

$output = new BufferedOutput();
$io = new SymfonyStyle(new ArrayInput([]), $output);
$runner = new Runner($output, dirname(__DIR__) . '/scripts');

// Fall 1: origin/main ist weiter, das lokale main hat einen ungepushten Commit und liegt zurück.
[$origin, $repo] = setUp("$tmp/ff");
$pushed = (function () use ($repo) {
    $other = dirname($repo) . '/other';
    sh('git clone -q ' . escapeshellarg(dirname($repo) . '/origin.git') . ' other', dirname($repo));
    sh('git config user.email t@example.invalid && git config user.name test && git config commit.gpgsign false', $other);
    $sha = commit($other, 'b.txt', 'pushed by someone');
    sh('git push -q origin main', $other);

    return $sha;
})();
sh('git branch -f main origin/main~0 && git fetch -q origin', $repo);
sh('git worktree add -q ' . escapeshellarg("$tmp/ff/wt-main") . ' main', $repo);
$baseSha = sh('git rev-parse main', $repo);
$localOnlySha = commit("$tmp/ff/wt-main", 'c.txt', 'local only');
sh('git worktree remove ' . escapeshellarg("$tmp/ff/wt-main"), $repo);
$p = new BranchPromotion($runner, $repo);
expect('zeigt den ungepushten lokalen Commit', 'local only', preg_replace('/^\S+ /', '', $p->localOnly('main')));
expect('zählt, was auf stage fehlt', '1', (string) $p->behindCount('origin/main', 'stage'));
expect('Fast-Forward klappt', '0', (string) $p->promote($io, 'origin/main', 'stage'));
expect('origin/stage = origin/main', $pushed, sh('git rev-parse origin/stage', $repo));
expect('lokaler Commit nicht auf stage', 'nein', sh("git merge-base --is-ancestor $localOnlySha origin/stage && echo ja || echo nein", $repo));
expect('Arbeitsbaum unberührt (Branch)', 'feature/x', sh('git branch --show-current', $repo));
expect('Arbeitsbaum unberührt (offene Änderung)', 'M a.txt', sh('git status --porcelain', $repo));
expect('lokales stage nachgezogen', $pushed, sh('git rev-parse stage 2>/dev/null || echo fehlt', $repo));
expect('nichts mehr offen', '0', (string) $p->behindCount('origin/main', 'stage'));

// Fall 2: stage hat einen eigenen Commit, kein Fast-Forward: Merge im Worktree, Arbeitsbaum bleibt.
[$origin, $repo] = setUp("$tmp/merge");
sh('git worktree add -q --detach ' . escapeshellarg("$tmp/merge/wt") . ' origin/stage', $repo);
commit("$tmp/merge/wt", 'hotfix.txt', 'stage only');
sh('git push -q origin HEAD:stage', "$tmp/merge/wt");
sh('git worktree remove --force ' . escapeshellarg("$tmp/merge/wt"), $repo);
sh('git worktree add -q --detach ' . escapeshellarg("$tmp/merge/wt2") . ' origin/main', $repo);
$mainSha = commit("$tmp/merge/wt2", 'b.txt', 'main work');
sh('git push -q origin HEAD:main', "$tmp/merge/wt2");
sh('git worktree remove --force ' . escapeshellarg("$tmp/merge/wt2"), $repo);
sh('git fetch -q origin', $repo);
$p = new BranchPromotion($runner, $repo);
expect('Merge im Worktree klappt', '0', (string) $p->promote($io, 'origin/main', 'stage'));
sh('git fetch -q origin', $repo);
expect('main-Commit ist auf stage', 'ja', sh("git merge-base --is-ancestor $mainSha origin/stage && echo ja || echo nein", $repo));
expect('Merge-Commit-Text', 'merge: main into stage', sh('git log -1 --format=%s origin/stage', $repo));
expect('Arbeitsbaum unberührt (Branch)', 'feature/x', sh('git branch --show-current', $repo));
expect('Arbeitsbaum unberührt (offene Änderung)', 'M a.txt', sh('git status --porcelain', $repo));
expect('kein Worktree übrig', '1', (string) count(array_filter(explode("\n", sh('git worktree list', $repo)))));

// Fall 3: Konflikt: Abbruch, nichts gepusht, kein Worktree übrig.
[$origin, $repo] = setUp("$tmp/conflict");
foreach (['stage' => 'stage side', 'main' => 'main side'] as $branch => $text) {
    sh('git worktree add -q --detach ' . escapeshellarg("$tmp/conflict/wt") . " origin/$branch", $repo);
    file_put_contents("$tmp/conflict/wt/a.txt", $text . "\n");
    sh('git commit -q -am ' . escapeshellarg($text) . " && git push -q origin HEAD:$branch", "$tmp/conflict/wt");
    sh('git worktree remove --force ' . escapeshellarg("$tmp/conflict/wt"), $repo);
}
sh('git fetch -q origin', $repo);
$stageBefore = sh('git rev-parse origin/stage', $repo);
$p = new BranchPromotion($runner, $repo);
expect('Konflikt bricht ab', '1', (string) $p->promote($io, 'origin/main', 'stage'));
sh('git fetch -q origin', $repo);
expect('stage unverändert', $stageBefore, sh('git rev-parse origin/stage', $repo));
expect('kein Worktree übrig', '1', (string) count(array_filter(explode("\n", sh('git worktree list', $repo)))));
expect('Arbeitsbaum unberührt (offene Änderung)', 'M a.txt', sh('git status --porcelain', $repo));

exit($failed);
