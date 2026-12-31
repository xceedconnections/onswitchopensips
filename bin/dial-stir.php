<?php

declare(strict_types=1);

/**
 * OpenSIPS STIR helper.
 *
 *   php bin/dial-stir.php <sip_username> <destination> <trunk_id> [caller_id]
 *
 * stdout:
 *   OFF                  trunk does not want PASSporT, or signing is not available
 *   ON <identity-value>  Identity header value, no "Identity:" prefix
 *
 * Always exit 0. A missing passport must not block the call.
 */

$root = dirname(__DIR__);
require $root . '/app/bootstrap.php';

use Onswitchopensips\App;
use Onswitchopensips\Services\StirShaken\StirShakenCertificateService;

$user = isset($argv[1]) ? (string) $argv[1] : '';
$dst = isset($argv[2]) ? (string) $argv[2] : '';
$tid = isset($argv[3]) ? (int) preg_replace('/\D+/', '', (string) $argv[3]) : 0;
$cli = isset($argv[4]) ? (string) $argv[4] : '';

$svc = new StirShakenCertificateService(App::db());
$res = $svc->identityForTrunk($tid, $user, $cli, $dst);
if (empty($res['send']) || !is_string($res['identity']) || $res['identity'] === '') {
    fwrite(STDOUT, "OFF\n");
    exit(0);
}
$identity = str_replace(["\r", "\n"], '', $res['identity']);
fwrite(STDOUT, 'ON ' . $identity . "\n");
exit(0);
