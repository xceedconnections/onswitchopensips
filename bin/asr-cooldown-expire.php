<?php

declare(strict_types=1);

/**
 * Expire ASR cool-downs and remove temporary SIP firewall denies.
 * When ASR cool-down is enabled, also score the last window_min of CDRs and trip users.
 * When disabled, skip the CDR scan.
 *
 * Cron (every minute):
 *   * * * * * root php /opt/onswitchopensips/current/bin/asr-cooldown-expire.php
 */

if (PHP_SAPI !== 'cli') {
    exit("CLI only\n");
}

require __DIR__ . '/../app/bootstrap.php';

use Onswitchopensips\App;
use Onswitchopensips\Services\Dial\AsrCooldownService;
use Onswitchopensips\Services\System\SipFirewallPolicyService;

$svc = new AsrCooldownService(App::db());
$cfg = $svc->config();
$r = $svc->expireBlocks();
// Feature off: only finish leftover unblocks, then stop. No CDR scan.
if (empty($cfg['enabled'])) {
    fwrite(STDOUT, sprintf(
        "asr_cooldown_expire skipped=disabled expired=%d unblocked_fw=%d\n",
        (int) ($r['expired'] ?? 0),
        (int) ($r['unblocked_fw'] ?? 0)
    ));
    exit(0);
}
$scan = $svc->scanRecentCdrs();
// Re-allow IPs whose cool-down just ended; keep active ASR IPs off the allow list.
// Skip the full firewall rewrite when nothing expired or tripped — the 1-minute
// ensure-sip-firewall cron already reconciles the allow list.
$needFw = ((int) ($r['expired'] ?? 0) > 0)
    || ((int) ($r['unblocked_fw'] ?? 0) > 0)
    || ((int) ($scan['tripped'] ?? 0) > 0);
if ($needFw) {
    try {
        (new SipFirewallPolicyService(App::db()))->ensure();
    } catch (\Throwable $e) {
        fwrite(STDERR, 'asr sip firewall policy: ' . $e->getMessage() . "\n");
    }
}
fwrite(STDOUT, sprintf(
    "asr_cooldown_expire expired=%d unblocked_fw=%d scan_enabled=%s scanned=%d tripped=%d window=%dm\n",
    (int) ($r['expired'] ?? 0),
    (int) ($r['unblocked_fw'] ?? 0),
    !empty($scan['enabled']) ? 'yes' : 'no',
    (int) ($scan['scanned'] ?? 0),
    (int) ($scan['tripped'] ?? 0),
    (int) ($scan['window_min'] ?? 0)
));
exit(0);
