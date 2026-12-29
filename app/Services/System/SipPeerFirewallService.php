<?php

declare(strict_types=1);

namespace Onswitchopensips\Services\System;

/**
 * Sync OS firewall allows for IP-based SIP peers (firewalld or ufw via helper).
 */
final class SipPeerFirewallService
{
    private const HELPER = '/usr/local/sbin/onswitchopensips-sip-peer-fw';

    public function available(): bool
    {
        return is_file(self::HELPER) && is_executable(self::HELPER);
    }

    /**
     * Allow peer IP (+ SIP listen / peer port) for this SIP username.
     *
     * @return array{ok:bool,detail:string}
     */
    public function sync(string $username, string $ip, int $peerPort): array
    {
        return $this->syncMany($username, [$ip], $peerPort);
    }

    /**
     * Allow multiple peer IPs for one SIP username.
     *
     * @param list<string> $ips
     * @return array{ok:bool,detail:string}
     */
    public function syncMany(string $username, array $ips, int $peerPort): array
    {
        $username = trim($username);
        $clean = [];
        foreach ($ips as $ip) {
            $ip = trim((string) $ip);
            if (filter_var($ip, FILTER_VALIDATE_IP)) {
                $clean[] = $ip;
            }
        }
        $clean = array_values(array_unique($clean));
        if ($username === '' || $clean === []) {
            return ['ok' => false, 'detail' => 'Invalid username or IP list'];
        }
        if ($peerPort < 0 || $peerPort > 65535) {
            $peerPort = 5060;
        }
        return $this->run(['sync', $username, implode(',', $clean), (string) $peerPort]);
    }

    /** @return array{ok:bool,detail:string} */
    public function remove(string $username): array
    {
        $username = trim($username);
        if ($username === '') {
            return ['ok' => false, 'detail' => 'Invalid username'];
        }
        return $this->run(['remove', $username]);
    }

    /**
     * Allow carrier/trunk signalling IP(s) on SIP listen port.
     *
     * @param list<string> $ips
     * @return array{ok:bool,detail:string}
     */
    public function syncTrunk(int $trunkId, array $ips, int $sipPort = 5060): array
    {
        if ($trunkId <= 0) {
            return ['ok' => false, 'detail' => 'Invalid trunk id'];
        }
        $clean = [];
        foreach ($ips as $ip) {
            $ip = trim((string) $ip);
            if (filter_var($ip, FILTER_VALIDATE_IP)) {
                $clean[] = $ip;
            }
        }
        $clean = array_values(array_unique($clean));
        if ($clean === []) {
            return $this->removeTrunk($trunkId);
        }
        if ($sipPort <= 0 || $sipPort > 65535) {
            $sipPort = 5060;
        }
        return $this->run(['sync-trunk', (string) $trunkId, implode(',', $clean), (string) $sipPort]);
    }

    /** @return array{ok:bool,detail:string} */
    public function removeTrunk(int $trunkId): array
    {
        if ($trunkId <= 0) {
            return ['ok' => false, 'detail' => 'Invalid trunk id'];
        }
        return $this->run(['remove-trunk', (string) $trunkId]);
    }

    /**
     * open = world SIP:5060 (password softphones). locked = only peer/trunk allows.
     *
     * @return array{ok:bool,detail:string}
     */
    public function ensureSipMode(string $mode): array
    {
        $mode = strtolower(trim($mode));
        if (!in_array($mode, ['open', 'locked'], true)) {
            return ['ok' => false, 'detail' => 'mode must be open|locked'];
        }
        return $this->run(['ensure-mode', $mode]);
    }

    /** Drop leftover installer UFW comments that are no longer managed here. */
    public function purgeLegacy(): array
    {
        return $this->run(['purge-legacy']);
    }

    /**
     * Replace SIP:5060 DENY rules for inactive user / SIP-user IPs.
     *
     * @param list<string> $ips
     * @return array{ok:bool,detail:string}
     */
    public function syncDeny(array $ips): array
    {
        $clean = [];
        foreach ($ips as $ip) {
            $ip = trim((string) $ip);
            if (filter_var($ip, FILTER_VALIDATE_IP)) {
                $clean[] = $ip;
            }
        }
        $clean = array_values(array_unique($clean));
        return $this->run(['sync-deny', $clean === [] ? '-' : implode(',', $clean)]);
    }

    /** @return list<string> */
    public function listUsers(): array
    {
        return array_keys($this->listPeerIps());
    }

    /** @return list<string> currently allowed peer, registered, and trunk IPs */
    public function listAllowedIps(): array
    {
        if (!$this->available()) {
            return [];
        }
        $out = [];
        $code = 0;
        exec('sudo -n ' . escapeshellarg(self::HELPER) . ' list 2>/dev/null', $out, $code);
        if ($code !== 0) {
            return [];
        }
        $ips = [];
        foreach ($out as $line) {
            $line = trim((string) $line);
            if (!preg_match('/^(?:user|trunk)=\S+\s+ips=(\S+)/', $line, $m)) {
                continue;
            }
            foreach (explode(',', $m[1]) as $ip) {
                $ip = trim($ip);
                if (filter_var($ip, FILTER_VALIDATE_IP)) {
                    $ips[$ip] = $ip;
                }
            }
        }
        return array_values($ips);
    }

    /**
     * @return array<string,list<string>> username => IPs
     */
    public function listPeerIps(): array
    {
        if (!$this->available()) {
            return [];
        }
        $out = [];
        $code = 0;
        exec('sudo -n ' . escapeshellarg(self::HELPER) . ' list 2>/dev/null', $out, $code);
        if ($code !== 0) {
            return [];
        }
        $peers = [];
        foreach ($out as $line) {
            if (!preg_match('/^user=(\S+)\s+ips=(\S+)/', trim((string) $line), $m)) {
                continue;
            }
            $ips = [];
            foreach (explode(',', $m[2]) as $ip) {
                $ip = trim($ip);
                if (filter_var($ip, FILTER_VALIDATE_IP)) {
                    $ips[] = $ip;
                }
            }
            $peers[$m[1]] = $ips;
        }
        return $peers;
    }

    /**
     * @param list<string> $args
     * @return array{ok:bool,detail:string}
     */
    private function run(array $args): array
    {
        if (!$this->available()) {
            return ['ok' => false, 'detail' => 'Firewall helper missing (run refresh-ui / install onswitchopensips-sip-peer-fw)'];
        }
        $cmd = 'sudo -n ' . escapeshellarg(self::HELPER);
        foreach ($args as $a) {
            $cmd .= ' ' . escapeshellarg($a);
        }
        $cmd .= ' 2>&1';
        $out = [];
        $code = 0;
        exec($cmd, $out, $code);
        $text = trim(implode("\n", $out));
        return ['ok' => $code === 0, 'detail' => $text !== '' ? $text : ($code === 0 ? 'ok' : 'firewall sync failed')];
    }
}
