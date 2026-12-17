<?php declare(strict_types=1);

// Prüft die Einstufung des Release-Testumfangs (ReleaseScope): erst erfundene Dateilisten, dann echte Releases aus dem
// Shop-Repo (nur lesend, git diff zwischen Release-Tags bzw. Commits).
// Aufruf: php tests/release-scope.php

use Essmann\DevOps\Shell\ReleaseScope;
use Essmann\DevOps\Shell\Runner;
use Symfony\Component\Console\Output\BufferedOutput;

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
/** @param list<string> $versionOnly */
function level(array $files, array $versionOnly = []): string
{
    return ReleaseScope::classify($files, $versionOnly)->level();
}

$p = 'custom/plugins/';
expect('Theme-SCSS', 'quick', level([$p . 'EssmannTheme/src/Resources/app/storefront/src/scss/partials/_teaser.scss']));
expect('Storefront-Twig', 'quick', level([$p . 'EssmannTheme/src/Resources/views/storefront/layout/footer/footer.html.twig']));
expect('Twig-Partial des Themes', 'quick', level([$p . 'EssmannTheme/src/Resources/views/storefront/component/product/detail/function-tab.html.twig']));
expect('Storefront-Snippet', 'quick', level([$p . 'ShopPlugin/src/Resources/snippet/de_DE/storefront.de-DE.json']));
expect('CHANGELOG und Doku', 'quick', level([$p . 'ShopPlugin/CHANGELOG.md', 'DEPLOYMENT.md']));
[$shopPluginVersion, $themeVersion] = ReleaseScope::VERSION_FILES;
expect('composer.json, nur Version', 'quick', level([$shopPluginVersion], [$shopPluginVersion]));
expect('composer.json, mehr als Version', 'full', level([$shopPluginVersion]));
expect('composer.json des Themes, nur Version', 'quick', level([$themeVersion], [$themeVersion]));
expect('beide composer.json, eine mit mehr als Version', 'full', level([$shopPluginVersion, $themeVersion], [$themeVersion]));
expect('PHP', 'full', level([$p . 'ShopPlugin/src/Service/FormMailService.php', $p . 'ShopPlugin/CHANGELOG.md']));
expect('Migration', 'full', level([$p . 'ShopPlugin/src/Migration/Migration1793400000CreateEssmannContactRequest.php']));
expect('eigenes Storefront-JS', 'full', level([$p . 'ShopPlugin/src/Resources/app/storefront/src/main.js']));
expect('Admin-SCSS', 'full', level([$p . 'ShopPlugin/src/Resources/app/administration/src/module/essmann-product/override/sw-product-detail-base/sw-product-detail-base.scss']));
expect('Admin-Twig', 'full', level([$p . 'ShopPlugin/src/Resources/app/administration/src/module/essmann-quote-request/page/essmann-quote-request-list/essmann-quote-request-list.html.twig']));
expect('Admin-Snippet', 'full', level([$p . 'ShopPlugin/src/Resources/app/administration/src/snippet/de-DE.json']));
expect('Mail-Template', 'full', level([$p . 'ShopPlugin/src/Resources/mail/order_confirmation/html.twig']));
expect('Config', 'full', level([$p . 'ShopPlugin/src/Resources/config/services.xml']));
expect('composer.lock', 'full', level(['composer.lock']));
$mixed = ReleaseScope::classify(['a.scss', 'b.php']);
expect('gemischt: Auslöser', 'b.php', implode(',', $mixed->triggers));
expect('gemischt: Darstellung', 'a.scss', implode(',', array_keys($mixed->display)));
expect('leer', 'true', var_export(ReleaseScope::classify([])->isEmpty(), true));

$versionDiff = "diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -3 +3 @@\n-    \"version\": \"1.0.60\",\n+    \"version\": \"1.0.61\",\n";
expect('Diff nur Version', 'true', var_export(ReleaseScope::onlyVersionChanged($versionDiff), true));
expect('Diff Version und require', 'false', var_export(ReleaseScope::onlyVersionChanged($versionDiff . "@@ -9 +9 @@\n-  \"php\": \"^8.2\"\n+  \"php\": \"^8.3\"\n"), true));
expect('leerer Diff', 'false', var_export(ReleaseScope::onlyVersionChanged(''), true));

$lock = static fn (string $version, string $ref, string $hash = 'a'): string => json_encode(['content-hash' => $hash, 'packages' => [
    ['name' => 'shopware/core', 'version' => $version, 'dist' => ['reference' => $ref]],
    ['name' => 'symfony/yaml', 'version' => 'v7.1.0', 'dist' => ['reference' => 'y1']],
], 'packages-dev' => []]);
expect('Lock gleich, anderer content-hash', 'true', var_export(ReleaseScope::sameAsLive('composer.lock', $lock('6.6.10.32', 'r1', 'a'), $lock('6.6.10.32', 'r1', 'b')), true));
expect('Lock andere Version', 'false', var_export(ReleaseScope::sameAsLive('composer.lock', $lock('6.6.10.33', 'r2'), $lock('6.6.10.32', 'r1')), true));
expect('Lock gleiche Version, andere Referenz', 'false', var_export(ReleaseScope::sameAsLive('composer.lock', $lock('6.6.10.32', 'r2'), $lock('6.6.10.32', 'r1')), true));
expect('Lock kaputt', 'false', var_export(ReleaseScope::sameAsLive('composer.lock', '{', $lock('6.6.10.32', 'r1')), true));
expect('composer.json gleich, andere Formatierung', 'true', var_export(ReleaseScope::sameAsLive('composer.json', '{"require":{"a/b":"1.0"}}', "{\n    \"require\": {\n        \"a/b\": \"1.0\"\n    }\n}\n"), true));
expect('composer.json anderes require', 'false', var_export(ReleaseScope::sameAsLive('composer.json', '{"require":{"a/b":"1.1"}}', '{"require":{"a/b":"1.0"}}'), true));
expect('composer.lock ohne Live-Abgleich', 'full', level(['composer.lock']));

// Echte Releases aus dem Shop-Repo (lesend). Fehlt das Repo, wird der Teil übersprungen.
$shop = getenv('HOME') . '/code/essmann-shop';
if (is_dir($shop . '/.git')) {
    $runner = new Runner(new BufferedOutput(), dirname(__DIR__) . '/scripts');
    // 1.0.61 (14.12.2026) ohne den Composer-Abgleich: ein Selektor in _teaser.scss, CHANGELOGs, Versionssprung
    $r = ReleaseScope::fromGit($runner, $shop, '6dcf427', '130c77a');
    expect('1.0.61 ohne Composer-Abgleich -> Schnell-Set', 'quick', $r->level());
    expect('  davon composer.json nur Version', 'nur das Versionsfeld', $r->display[$shopPluginVersion] ?? '-');
    // 1.0.61 ganz: enthält 6dcf427 (composer.json und composer.lock mit Live abgeglichen)
    $r = ReleaseScope::fromGit($runner, $shop, '0ae329c', '130c77a');
    expect('1.0.61 ganz -> volle Suite', 'full', $r->level());
    expect('  Auslöser', 'composer.json,composer.lock', implode(',', $r->triggers));
    // Live hat schon den Composer-Stand von stage (wie nach 6dcf427): Schnell-Set. Live simuliert aus Git, kein SSH.
    $at = static fn (string $ref): callable => static fn (string $file): ?string => $runner->tryCapture('git show ' . escapeshellarg($ref . ':' . $file), $shop);
    $r = ReleaseScope::fromGit($runner, $shop, '0ae329c', '130c77a', $at('130c77a'));
    expect('1.0.61, Live hat den Composer-Stand -> Schnell-Set', 'quick', $r->level());
    expect('  Grund', 'gleicher Stand wie auf Live', $r->display['composer.lock'] ?? '-');
    $r = ReleaseScope::fromGit($runner, $shop, '0ae329c', '130c77a', $at('0ae329c'));
    expect('1.0.61, Live auf altem Composer-Stand -> volle Suite', 'full', $r->level());
    $r = ReleaseScope::fromGit($runner, $shop, '0ae329c', '130c77a', static fn (): ?string => null);
    expect('1.0.61, Live nicht lesbar -> volle Suite', 'full', $r->level());
    // 1.0.60: Mail-Templates und Composer-Abgleich
    $r = ReleaseScope::fromGit($runner, $shop, 'c88c7d0~1', '0ae329c');
    expect('Release 1.0.60 -> volle Suite', 'full', $r->level());
} else {
    echo "übersprungen: kein Shop-Repo unter $shop\n";
}

exit($failed);
