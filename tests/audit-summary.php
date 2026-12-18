<?php declare(strict_types=1);

// Prüft die Auswertung von `composer audit --format=json` (AuditCommand::summarize) mit erfundenen Ergebnissen.
// Aufruf: php tests/audit-summary.php

use Essmann\DevOps\Command\AuditCommand;

require dirname(__DIR__) . '/vendor/autoload.php';

$failed = 0;
function expect(string $what, mixed $expected, mixed $actual): void
{
    global $failed;
    if ($expected === $actual) {
        printf("ok    %s\n", $what);
    } else {
        printf("FEHLT %s\n      erwartet: %s\n      war:      %s\n", $what, var_export($expected, true), var_export($actual, true));
        $failed = 1;
    }
}

$none = AuditCommand::summarize([]);
expect('ohne Hinweise: 0', 0, $none['count']);
expect('ohne Hinweise: keine Pakete', [], $none['packages']);

// composer liefert je Paket eine Liste oder (bei nicht fortlaufenden Schlüsseln) ein Objekt
$mixed = AuditCommand::summarize([
    'symfony/mime' => [['severity' => 'high'], ['severity' => 'medium']],
    'shopware/core' => ['PKSA-1' => ['severity' => 'high'], 'PKSA-2' => ['severity' => 'low']],
    'symfony/psr-http-message-bridge' => [['severity' => 'critical']],
    'empty/package' => [],
]);
expect('Hinweise gezählt', 5, $mixed['count']);
expect('Pakete sortiert, leere ausgelassen', ['shopware/core', 'symfony/mime', 'symfony/psr-http-message-bridge'], $mixed['packages']);
expect('höchste Schwere', 'critical', $mixed['severity']);

$unknown = AuditCommand::summarize(['a/b' => [['title' => 'ohne Schwere']]]);
expect('Schwere fehlt: unbekannt', 'unbekannt', $unknown['severity']);

exit($failed);
