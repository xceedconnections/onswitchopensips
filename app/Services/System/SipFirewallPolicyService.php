<?php

declare(strict_types=1);

namespace Onswitchopensips\Services\System;

use Onswitchopensips\App;
use Onswitchopensips\Integrations\OpenSIPS\OpensipsProvisioner;
use Onswitchopensips\Services\Sip\SipOptionsProbe;
use Onswitchopensips\Support\CustomerAccountStatus;
use Onswitchopensips\Support\SipHosts;
use PDO;

/**
 * Keep SIP:5060 locked to allow-listed peer/trunk/registered IPs whenever IP peers
 * or carrier trunks exist. Inactive SIP users and Suspended/Closed customers have
 * their IPs removed from the allow list and denied on 5060 immediately.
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

    /** True when any active password-based SIP user exists on an active customer. */
    public function hasPasswordSipUsers(): bool
    {
        try {
            $n = (int) $this->db()->query(
                "SELECT COUNT(*) FROM sip_accounts s
                 LEFT JOIN customers c ON c.id = s.customer_id
                 WHERE s.status = 'active'
                   AND (c.id IS NULL OR LOWER(COALESCE(c.status, 'active')) = 'active')
                   AND LOWER(COALESCE(NULLIF(TRIM(s.connection_mode), ''), 'dynamic'))
                       IN ('dynamic', 'password', 'digest')"
            )->fetchColumn();
            return $n > 0;
        } catch (\Throwable) {
            return true; // fail open so softphones keep working
        }
    }

    /** True when at least one signalling-allowed IP-auth SIP peer is configured. */
    public function hasIpAuthPeers(): bool
    {
        try {
            $n = (int) $this->db()->query(
                "SELECT COUNT(*) FROM sip_accounts s
                 LEFT JOIN customers c ON c.id = s.customer_id
                 WHERE s.status = 'active'
                   AND (c.id IS NULL OR LOWER(COALESCE(c.status, 'active')) = 'active')
                   AND (
                     LOWER(COALESCE(s.connection_mode, '')) = 'ip'
                     OR LOWER(TRIM(COALESCE(s.sip_host, 'dynamic'))) NOT IN ('', 'dynamic')
                   )"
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
        $this->syncFail2banAllow();
        return [
            'ok' => $res['ok'],
            'detail' => $res['detail'],
            'mode' => $mode,
        ];
    }

    /** Keep active peer/trunk IPs off fail2ban so activate restores signalling immediately. */
    private function syncFail2banAllow(): void
    {
        try {
            $f2b = new Fail2banService();
            if (!$f2b->available()) {
                return;
            }
            $ips = (new SipPeerFirewallService())->listAllowedIps();
            sort($ips);
            $sigFile = '/var/lib/onswitchopensips/sip-f2b-allow.sig';
            $ensureStamp = '/var/lib/onswitchopensips/sip-f2b-ensure.stamp';
            $sig = implode(',', $ips);
            $prev = is_file($sigFile) ? trim((string) @file_get_contents($sigFile)) : '';
            $ensureAge = is_file($ensureStamp) ? (time() - (int) @filemtime($ensureStamp)) : 9999;
            if ($prev !== $sig || $ensureAge >= 600) {
                $f2b->ensureSip();
                @touch($ensureStamp);
            }
            if ($ips !== [] && $prev !== $sig) {
                $f2b->unbanMany($ips, Fail2banService::JAIL_SIP);
            }
            if ($prev !== $sig) {
                @file_put_contents($sigFile, $sig);
            }
        } catch (\Throwable $e) {
            error_log('[onswitchopensips] fail2ban allow sync: ' . $e->getMessage());
        }
    }

    /** Re-sync peer, trunk, and registered-contact allows; drop stale carrier ACL IPs. */
    public function reconcileAllowList(): void
    {
        $fw = new SipPeerFirewallService();
        if ($fw->available()) {
            $fw->purgeLegacy();
        }
        $keep = [];
        $deny = [];
        $this->reconcilePeers($fw, $keep, $deny);
        $trunkIps = $this->reconcileTrunks($fw);
        foreach ($trunkIps as $ip) {
            $keep[$ip] = $ip;
        }
        $this->reconcileIpEndpoints($fw, $keep, $deny);
        $this->reconcileRegistered($fw, $keep, $deny);
        $this->applyAsrCooldownDeny($fw, $keep, $deny);
        $this->pruneCarrierAcl($trunkIps);
        $denyIps = [];
        foreach ($deny as $ip) {
            if ($ip !== '' && !isset($keep[$ip])) {
                $denyIps[] = $ip;
            }
        }
        if ($fw->available()) {
            $fw->syncDeny($denyIps);
        }
    }

    /**
     * @param array<string,string> $keep
     * @param array<string,string> $deny
     */
    private function reconcilePeers(SipPeerFirewallService $fw, array &$keep, array &$deny): void
    {
        try {
            $rows = $this->db()->query(
                'SELECT s.username, s.status, s.sip_host, s.sip_port, s.connection_mode, c.status AS customer_status
                 FROM sip_accounts s
                 LEFT JOIN customers c ON c.id = s.customer_id'
            )->fetchAll(PDO::FETCH_ASSOC) ?: [];
        } catch (\Throwable) {
            return;
        }
        $asrHold = $this->asrCooldownUsers();
        foreach ($rows as $row) {
            $user = trim((string) ($row['username'] ?? ''));
            if ($user === '') {
                continue;
            }
            $ips = SipHosts::parse((string) ($row['sip_host'] ?? ''));
            $mode = strtolower(trim((string) ($row['connection_mode'] ?? '')));
            $ipPeer = $mode === 'ip' || $ips !== [];
            $allowed = $this->sipMaySignal($row) && $ipPeer && $ips !== []
                && empty($asrHold[strtolower($user)]);
            if ($allowed) {
                $port = (int) ($row['sip_port'] ?? 5060);
                $fw->syncMany($user, $ips, $port > 0 ? $port : 5060);
                foreach ($ips as $ip) {
                    $keep[$ip] = $ip;
                }
            } else {
                $fw->remove($user);
                foreach ($ips as $ip) {
                    $deny[$ip] = $ip;
                }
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

    /**
     * @param array<string,string> $keep
     * @param array<string,string> $deny
     */
    private function reconcileIpEndpoints(SipPeerFirewallService $fw, array &$keep, array &$deny): void
    {
        try {
            $rows = $this->db()->query(
                'SELECT e.id, e.ip_address, e.status, c.status AS customer_status
                 FROM ip_endpoints e
                 LEFT JOIN customers c ON c.id = e.customer_id'
            )->fetchAll(PDO::FETCH_ASSOC) ?: [];
        } catch (\Throwable) {
            return;
        }
        $asrIps = $this->asrBlockedIps();
        foreach ($rows as $row) {
            $id = (int) ($row['id'] ?? 0);
            $ip = trim((string) ($row['ip_address'] ?? ''));
            if ($id <= 0 || !filter_var($ip, FILTER_VALIDATE_IP)) {
                continue;
            }
            $key = 'ipe.' . $id;
            $endpointActive = strtolower(trim((string) ($row['status'] ?? ''))) === 'active';
            $customerOk = CustomerAccountStatus::allowsDialing((string) ($row['customer_status'] ?? 'active'));
            if ($endpointActive && $customerOk && empty($asrIps[$ip])) {
                $fw->syncMany($key, [$ip], 5060);
                $keep[$ip] = $ip;
            } else {
                $fw->remove($key);
                $deny[$ip] = $ip;
            }
        }
    }

    /**
     * @param array<string,string> $keep
     * @param array<string,string> $deny
     */
    private function reconcileRegistered(SipPeerFirewallService $fw, array &$keep, array &$deny): void
    {
        $keepUsers = [];
        $allowedUsers = $this->signallingAllowedUsernames();
        $asrHold = $this->asrCooldownUsers();
        foreach ($asrHold as $asrUser => $_) {
            unset($allowedUsers[$asrUser]);
        }
        try {
            $prov = OpensipsProvisioner::fromConfig();
            $contacts = $prov->enabled() ? $prov->registeredContacts() : [];
        } catch (\Throwable) {
            $contacts = [];
        }
        $listedIps = $fw->listPeerIps();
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
            $userKey = strtolower($user);
            if (empty($allowedUsers[$userKey])) {
                foreach ($ips as $ip) {
                    $deny[$ip] = $ip;
                }
                $fw->remove('reg.' . $user);
                continue;
            }
            $key = 'reg.' . $user;
            $keepUsers[$key] = true;
            $fw->syncMany($key, $ips, 5060);
            foreach ($ips as $ip) {
                $keep[$ip] = $ip;
            }
        }
        foreach ($fw->listUsers() as $listed) {
            if (!str_starts_with($listed, 'reg.') || !empty($keepUsers[$listed])) {
                continue;
            }
            foreach ($listedIps[$listed] ?? [] as $ip) {
                $deny[$ip] = $ip;
            }
            $fw->remove($listed);
        }
    }

    /** @return array<string,true> lowercase usernames that may send SIP */
    private function signallingAllowedUsernames(): array
    {
        $out = [];
        try {
            $rows = $this->db()->query(
                'SELECT s.username, s.status, s.connection_mode, s.sip_host, c.status AS customer_status
                 FROM sip_accounts s
                 LEFT JOIN customers c ON c.id = s.customer_id'
            )->fetchAll(PDO::FETCH_ASSOC) ?: [];
        } catch (\Throwable) {
            return [];
        }
        foreach ($rows as $row) {
            $user = strtolower(trim((string) ($row['username'] ?? '')));
            if ($user !== '' && $this->sipMaySignal($row)) {
                $out[$user] = true;
            }
        }
        return $out;
    }

    /**
     * ASR cool-down IPs stay off the allow list until the timer ends, then ensure() re-adds them.
     *
     * @param array<string,string> $keep
     * @param array<string,string> $deny
     */
    private function applyAsrCooldownDeny(SipPeerFirewallService $fw, array &$keep, array &$deny): void
    {
        foreach ($this->asrBlockedIps() as $ip) {
            unset($keep[$ip]);
            $deny[$ip] = $ip;
        }
        foreach (array_keys($this->asrCooldownUsers()) as $user) {
            $fw->remove($user);
            $fw->remove('reg.' . $user);
        }
    }

    /** @return array<string,true> lowercase usernames currently in ASR cool-down */
    private function asrCooldownUsers(): array
    {
        $out = [];
        try {
            $st = $this->db()->query(
                'SELECT username FROM asr_cooldown_blocks WHERE until_unix > UNIX_TIMESTAMP()'
            );
            if ($st === false) {
                return [];
            }
            foreach ($st->fetchAll(PDO::FETCH_COLUMN) ?: [] as $user) {
                $user = strtolower(trim((string) $user));
                if ($user !== '') {
                    $out[$user] = true;
                }
            }
        } catch (\Throwable) {
            return [];
        }
        return $out;
    }

    /** @return array<string,true> */
    private function asrBlockedIps(): array
    {
        $out = [];
        try {
            $st = $this->db()->query(
                'SELECT blocked_ip FROM asr_cooldown_blocks WHERE until_unix > UNIX_TIMESTAMP()'
            );
            if ($st === false) {
                return [];
            }
            foreach ($st->fetchAll(PDO::FETCH_COLUMN) ?: [] as $csv) {
                foreach (preg_split('/[\s,;|]+/', (string) $csv) ?: [] as $ip) {
                    $ip = trim((string) $ip);
                    if (filter_var($ip, FILTER_VALIDATE_IP)) {
                        $out[$ip] = true;
                    }
                }
            }
        } catch (\Throwable) {
            return [];
        }
        return $out;
    }

    /** @param array<string,mixed> $row */
    private function sipMaySignal(array $row): bool
    {
        if (strtolower(trim((string) ($row['status'] ?? ''))) !== 'active') {
            return false;
        }
        $customerStatus = (string) ($row['customer_status'] ?? 'active');
        if ($customerStatus !== '' && !CustomerAccountStatus::allowsDialing($customerStatus)) {
            return false;
        }
        $mode = strtolower(trim((string) ($row['connection_mode'] ?? '')));
        $ips = SipHosts::parse((string) ($row['sip_host'] ?? ''));
        if ($mode === 'ip' || $ips !== []) {
            return $ips !== [];
        }
        // Password / dynamic users are allowed only after REGISTER adds their contact IP.
        return true;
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
        return SipOptionsProbe::resolvedIps($host);
    }
}
