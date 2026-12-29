<?php

declare(strict_types=1);

/**
 * Cron/CLI: lock SIP:5060 to active peer/trunk/registered IPs when IP peers or trunks exist.
 * Inactive users and SIP users have their IPs denied. Password-only installs stay world-open so REGISTER can reach the switch.
 */

$root = dirname(__DIR__);
require $root . '/app/bootstrap.php';

use Onswitchopensips\Services\System\SipFirewallPolicyService;

$res = (new SipFirewallPolicyService())->ensure();
fwrite(STDOUT, ($res['ok'] ? 'OK' : 'ERR') . ' mode=' . $res['mode'] . ' ' . $res['detail'] . "\n");
exit($res['ok'] ? 0 : 1);
