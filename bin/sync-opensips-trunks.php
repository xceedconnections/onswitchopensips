<?php

declare(strict_types=1);

/**
 * Push all Onswitchopensips trunks + routing rules into OpenSIPS (drouting / address / uac_registrant).
 *
 *   sudo -u onswitchopensips env ONSWITCHOPENSIPS_ENV_FILE=/etc/onswitchopensips/onswitchopensips.env \
 *     php /opt/onswitchopensips/current/bin/sync-opensips-trunks.php
 */

$root = dirname(__DIR__);
require $root . '/app/bootstrap.php';

use Onswitchopensips\App;
use Onswitchopensips\Integrations\OpenSIPS\OpensipsProvisioner;
use Onswitchopensips\Services\Routing\OpensipsRoutingSync;

$prov = OpensipsProvisioner::fromConfig();
$sync = new OpensipsRoutingSync(App::db(), $prov);
$result = $sync->syncAll();

echo "Synced trunks={$result['trunks']} rules={$result['rules']}\n";
foreach ($result['warnings'] as $w) {
    fwrite(STDERR, "WARN: {$w}\n");
}
exit($result['warnings'] ? 2 : 0);
