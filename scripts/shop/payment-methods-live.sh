#!/usr/bin/env bash
# Gibt die aktiven Zahlarten von PayPal, Mollie und Amazon Pay einer Shop-Installation aus (technical_name, eine je Zeile).
# Ändert nichts. Gestartet per `ops shop:payments:sandbox stage`, das damit Live als Vorlage liest.
# Umgebung: ROOT, PHP
set -u
cd "$ROOT" 2>/dev/null || { echo "Wurzel fehlt: $ROOT" >&2; exit 1; }
# Der PHP-Code geht per stdin hinein (wie in probe.sh), damit keine zweite Shell die $-Variablen verschluckt
$PHP 2>/dev/null <<'PHP'
<?php
error_reporting(0);
require 'vendor/autoload.php';
(new Symfony\Component\Dotenv\Dotenv())->usePutenv()->bootEnv(getcwd() . '/.env');
echo implode("\n", Shopware\Core\Kernel::getConnection()->fetchFirstColumn(
    "SELECT technical_name FROM payment_method
     WHERE active = 1 AND technical_name IS NOT NULL
       AND (handler_identifier LIKE '%PayPal%' OR handler_identifier LIKE '%Mollie%' OR handler_identifier LIKE '%Amazon%')
     ORDER BY technical_name"
)), "\n";
PHP
