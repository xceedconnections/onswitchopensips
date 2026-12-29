<?php

declare(strict_types=1);

namespace Onswitchopensips\Services\System;

use Onswitchopensips\App;
use Onswitchopensips\Integrations\OpenSIPS\OpensipsProvisioner;
use Onswitchopensips\Support\SipHosts;
use PDO;

/**
 * Keep SIP:5060 locked to allow-listed peer/trunk/registered IPs whenever IP peers
 * or carrier trunks exist. Password users are allowed only from their live REGISTER
 * contact IP. World-open 5060 is reserved for password-only installs.
 */
final class SipFirewallPolicyService
{
    public function __construct(private ?PDO $pdo = null)
    {
    }

    private function db(): PDO
    {
        return $this->pdo ?? App::db();
    }

    /** True when any active password-based SIP user exists. */
    public function hasPasswordSipUsers(): bool
    {
        try {
            $n = (int) $this->db()->query(
                "SELECT COUNT(*) FROM sip_accounts
                 WHERE status = 'active'
                   AND LOWER(COALESCE(NULLIF(TRIM(connection_mode), ''), 'dynamic'))
                       IN ('dynamic', 'password', 'digest')"
            )->fetchColumn();
            return $n > 0;
        } catch (\Throwable) {
            return true; // fail open so softphones keep working
        }
    }

    /** True when at least one active IP-auth SIP peer is configured. */
    public function hasIpAuthPeers(): bool
    {
        try {
            $n = (int) $this->db()->query(
                "SELECT COUNT(*) FROM sip_accounts
                 WHERE status = 'active'
                   AND LOWER(COALESCE(connection_mode, '')) = 'ip'"
            )->fetchColumn();
            return $n > 0;
        } catch (\Throwable) {
            return false;
        }
    }

    public function hasActiveTrunks(): bool
    {
        try {
            $n = (int) $this->db()->query(
                "SELECT COUNT(*) FROM carrier_trunks WHERE status = 'active'"
            )->fetchColumn();
            return $n > 0;
        } catch (\Throwable) {
            return false;
        }
    }

    /**
     * open  = world SIP:5060 (password-only installs)
     * locked = only allow-listed peer/trunk/registered IPs
     *
     * @return array{ok:bool,detail:string,mode:string}
     */
    public function ensure(): array
    {
        $this->reconcileAllowList();
        $fw = new SipPeerFirewallService();
        // Lock whenever the switch has IP peers or trunks. Unused password accounts
        // must not keep 5060 open to the world.
        if ($this->hasIpAuthPeers() || $this->hasActiveTrunks()) {
            $mode = 'locked';
        } elseif ($this->hasPasswordSipUsers() || !$this->hasIpAuthPeers()) {
            $mode = 'open';
        } else {
            $mode = 'locked';
        }
        $res = $fw->ensureSipMode($mode);
        return [
            'ok' => $res['ok'],
            'detail' => $res['detail'],
            'mode' => $mode,
        ];
    }

    /** Re-sync peer, trunk, and registered-contact allows; drop stale carrier ACL IPs. */
    public function reconcileAllowList(): void
    {
        $fw = new SipPeerFirewallService();
        if ($fw->available()) {
            $fw->purgeLegacy();
        }
        $this->reconcilePeers($fw);
        $trunkIps = $this->reconcileTrunks($fw);
        $this->reconcileRegistered($fw);
        $this->pruneCarrierAcl($trunkIps);
    }

    private function reconcilePeers(SipPeerFirewallService $fw): void
    {
        try {
            $rows = $this->db()->query(
                'SELECT username, status, sip_host, sip_port, connection_mode FROM sip_accounts'
            )->fetchAll(PDO::FETCH_ASSOC) ?: [];
        } catch (\Throwable) {
            return;
        }
        foreach ($rows as $row) {
            $user = trim((string) ($row['username'] ?? ''));
            if ($user === '') {
                continue;
            }
            $mode = strtolower(trim((string) ($row['connection_mode'] ?? '')));
            $active = strtolower(trim((string) ($row['status'] ?? ''))) === 'active';
            $ips = SipHosts::parse((string) ($row['sip_host'] ?? ''));
            if ($active && $mode === 'ip' && $ips !== []) {
                $port = (int) ($row['sip_port'] ?? 5060);
                $fw->syncMany($user, $ips, $port > 0 ? $port : 5060);
            } else {
                $fw->remove($user);
            }
        }
    }

    /**
     * @return list<string> resolved IPs that belong to active trunks
     */
    private function reconcileTrunks(SipPeerFirewallService $fw): array
    {
        $all = [];
        try {
            $rows = $this->db()->query(
                'SELECT id, host, port, status FROM carrier_trunks'
            )->fetchAll(PDO::FETCH_ASSOC) ?: [];
        } catch (\Throwable) {
            return [];
        }
        foreach ($rows as $row) {
            $id = (int) ($row['id'] ?? 0);
            if ($id <= 0) {
                continue;
            }
            $active = strtolower(trim((string) ($row['status'] ?? ''))) === 'active';
            $ips = $this->resolveHostIps((string) ($row['host'] ?? ''));
            $port = (int) ($row['port'] ?? 5060);
            if ($active && $ips !== []) {
                $fw->syncTrunk($id, $ips, $port > 0 ? $port : 5060);
                foreach ($ips as $ip) {
                    $all[$ip] = $ip;
                }
            } else {
                $fw->removeTrunk($id);
            }
        }
        return array_values($all);
    }

    private function reconcileRegistered(SipPeerFirewallService $fw): void
    {
        $keep = [];
        try {
            $prov = OpensipsProvisioner::fromConfig();
            $contacts = $prov->enabled() ? $prov->registeredContacts() : [];
        } catch (\Throwable) {
            $contacts = [];
        }
        foreach ($contacts as $user => $info) {
            $user = trim((string) $user);
            if ($user === '' || !preg_match('/^[A-Za-z0-9._-]{1,48}$/', $user)) {
                continue;
            }
            $ips = [];
            $received = trim((string) ($info['received'] ?? ''));
            if (preg_match('/(?:sip:)?([0-9a-fA-F:.]+)/', $received, $m) && filter_var($m[1], FILTER_VALIDATE_IP)) {
                $ips[] = $m[1];
            }
            $contact = trim((string) ($info['contact'] ?? ''));
            if (preg_match('/([0-9]{1,3}(?:\.[0-9]{1,3}){3})/', $contact, $m) && filter_var($m[1], FILTER_VALIDATE_IP)) {
                $ips[] = $m[1];
            }
            $ips = array_values(array_unique($ips));
            if ($ips === []) {
                continue;
            }
            $key = 'reg.' . $user;
            $keep[$key] = true;
            $fw->syncMany($key, $ips, 5060);
        }
        foreach ($fw->listUsers() as $listed) {
            if (str_starts_with($listed, 'reg.') && empty($keep[$listed])) {
                $fw->remove($listed);
            }
        }
    }

    /** @param list<string> $trunkIps */
    private function pruneCarrierAcl(array $trunkIps): void
    {
        try {
            $prov = OpensipsProvisioner::fromConfig();
            if (!$prov->enabled()) {
                return;
            }
            $os = $prov->pdo();
            if ($os === null) {
                return;
            }
            $keep = [];
            foreach ($trunkIps as $ip) {
                $keep[$ip] = true;
            }
            $rows = $os->query('SELECT id, ip, context_info FROM address WHERE grp = 2')->fetchAll(PDO::FETCH_ASSOC) ?: [];
            $removed = 0;
            $del = $os->prepare('DELETE FROM address WHERE id = ?');
            foreach ($rows as $row) {
                $ip = trim((string) ($row['ip'] ?? ''));
                if ($ip === '' || isset($keep[$ip])) {
                    continue;
                }
                $del->execute([(int) $row['id']]);
                $removed++;
            }
            if ($removed > 0) {
                $prov->reloadAddresses();
            }
        } catch (\Throwable $e) {
            error_log('[onswitchopensips] prune carrier ACL: ' . $e->getMessage());
        }
    }

    /** @return list<string> */
    private function resolveHostIps(string $host): array
    {
        $host = trim($host);
        if ($host === '') {
            return [];
        }
        if (filter_var($host, FILTER_VALIDATE_IP)) {
            return [$host];
        }
        $ips = [];
        $v4 = @gethostbynamel($host);
        if (is_array($v4)) {
            foreach ($v4 as $ip) {
                if (filter_var($ip, FILTER_VALIDATE_IP)) {
                    $ips[] = $ip;
                }
            }
        }
        return array_values(array_unique($ips));
    }
}
