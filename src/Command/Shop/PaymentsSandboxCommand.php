<?php declare(strict_types=1);

namespace Essmann\DevOps\Command\Shop;

use Essmann\DevOps\Command\OpsCommand;
use Essmann\DevOps\Shell\ShellException;
use Symfony\Component\Console\Attribute\AsCommand;
use Symfony\Component\Console\Command\Command;
use Symfony\Component\Console\Input\InputArgument;
use Symfony\Component\Console\Input\InputInterface;
use Symfony\Component\Console\Output\OutputInterface;
use Symfony\Component\Console\Style\SymfonyStyle;

#[AsCommand(
    name: 'shop:payments:sandbox',
    description: 'PayPal, Mollie und Amazon Pay auf Stage in den Sandbox-/Testmodus stellen und die Zahlarten von Live einschalten',
)]
final class PaymentsSandboxCommand extends OpsCommand
{
    protected function configure(): void
    {
        $this
            ->addArgument('target', InputArgument::REQUIRED, 'stage')
            ->setHelp(<<<'HELP'
Liest auf Live (nur lesend), welche Zahlarten von PayPal, Mollie und Amazon Pay aktiv sind. Auf Stage setzt der
Befehl dann SwagPayPal.settings.sandbox, MolliePayments.config.testMode und SwagAmazonPay.settings.sandbox auf
true, global und in jeder Verkaufskanal-Überschreibung, prüft das und schaltet erst danach dieselben Zahlarten
wie auf Live ein. Fällt die Prüfung durch, sind alle drei Anbieter auf Stage aus. Zum Schluss die Cache-Kette.

Die Zugänge kommen mit dem Live-Dump (PayPal-Sandbox-App, Mollie-Testschlüssel). Läuft auch automatisch am Ende
von `ops shop:db:sync stage`. ddev bleibt bei Vorkasse und Rechnung, Live ist nie ein Ziel.

  ops shop:payments:sandbox stage
HELP);
    }

    protected function execute(InputInterface $input, OutputInterface $output): int
    {
        $io = new SymfonyStyle($input, $output);
        if ($input->getArgument('target') !== 'stage') {
            return $this->failure($io, 'Sandbox-Zahlarten gibt es nur auf stage.');
        }
        $shop = $this->environments->app('shop');
        $live = $shop->environment('live');
        $stage = $shop->environment('stage');
        $runner = $this->runner($output);

        $io->title('Sandbox-Zahlarten auf Stage');
        try {
            $raw = $runner->scriptCapture($live, 'shop/payment-methods-live.sh', ['ROOT' => $live->root, 'PHP' => $live->php], 60);
        } catch (ShellException $e) {
            return $this->failure($io, 'Zahlarten von Live nicht lesbar: ' . $e->getMessage());
        }
        $methods = array_values(array_filter(
            array_map('trim', explode("\n", $raw)),
            static fn (string $line): bool => preg_match('/^[a-z0-9_]+$/', $line) === 1,
        ));
        if ($methods === []) {
            return $this->failure($io, 'Auf Live sind keine Zahlarten von PayPal, Mollie oder Amazon Pay aktiv (oder die Abfrage lieferte nichts).');
        }
        $io->text('Auf Live aktiv: ' . implode(', ', $methods));

        $rc = $runner->script($stage, 'shop/payments-sandbox-stage.sh', [
            'ROOT' => $stage->root,
            'PHP' => $stage->php,
            'URL' => $stage->url,
            'METHODS' => implode(' ', $methods),
        ], [], false);
        if ($rc !== 0) {
            return $this->failure($io, sprintf('Sandbox-Umstellung auf Stage ist mit Code %d abgebrochen.', $rc));
        }
        $io->success('Stage zahlt nur gegen Sandboxen. Testzugänge: PayPal-Sandbox-Käuferkonto, Mollie-Testkarten.');

        return Command::SUCCESS;
    }
}
