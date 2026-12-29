<?php

declare(strict_types=1);

namespace Onswitchopensips\Controllers;

use Onswitchopensips\Http\Request;
use Onswitchopensips\Http\Response;
use Onswitchopensips\Services\System\HealthService;

final class SystemController extends BaseController
{
    public function status(Request $r, array $p = []): Response
    {
        // Access gated by Access → System Status via FeatureVisibilityMiddleware.
        $checks = (new HealthService())->run($this->db());
        $counts = [];
        foreach (['users', 'customers', 'cdrs', 'ledger_entries', 'audit_logs'] as $t) {
            $counts[$t] = (int) $this->db()->query("SELECT COUNT(*) FROM `{$t}`")->fetchColumn();   // fixed table names
        }
        $sipDomain = (string) \Onswitchopensips\App::config('app.integrations.opensips.sip_domain', '');
        $sipTip = 'Softphone: Domain=' . ($sipDomain !== '' ? $sipDomain : 'portal SIP domain')
            . ' · Port=5060 · Transport=UDP. If phones cannot register, on the server run: '
            . 'sudo bash /opt/onswitchopensips-src/deploy/fix-udp-5060.sh '
            . '(opens host FW + OpenSIPS SIP/RTP; with /etc/onswitchopensips/hcloud.token also opens Hetzner Cloud Firewall). '
            . 'Magnus IP-peer trunks never show Registered — only Register-mode user/pass do.';
        return $this->view('system/status', [
            'title' => 'System Status',
            'checks' => $checks,
            'counts' => $counts,
            'php' => PHP_VERSION,
            'time' => \Onswitchopensips\Services\System\HostMetricsService::viewerClock(),
            'sipTip' => $sipTip,
        ]);
    }
}
