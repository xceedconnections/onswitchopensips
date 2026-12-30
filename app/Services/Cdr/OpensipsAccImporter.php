<?php

declare(strict_types=1);

namespace Onswitchopensips\Services\Cdr;

use Onswitchopensips\Integrations\OpenSIPS\OpensipsProvisioner;
use Onswitchopensips\Support\CallerIp;
use PDO;

/**
 * Pull OpenSIPS acc / missed_calls into the portal CDR ingest queue so failed
 * and completed calls appear under CDRs / Failed CDRs.
 */
final class OpensipsAccImporter
{
    private static bool $stateTableReady = false;
    private static bool $attemptLegsReady = false;
    /** @var array<string, list<string>> */
    private static array $tableColumns = [];
    /** @var array<string, ?string> */
    private array $ipUserCache = [];
    /** @var array<string, bool> */
    private array $sipExistsCache = [];
    /** @var array<string, bool> */
    private array $sipDisabledCache = [];
    /** @var array<int, ?string> */
    private array $trunkNameCache = [];
    /** @var array<string, array{at:int,pair:array{0:string,1:string}}> */
    private array $mediaPolicyCache = [];
    /** @var array<string, array{at:int,ip:string}> */
    private array $webClientIpCache = [];
    private ?string $soleSipUsername = null;
    private bool $soleSipLoaded = false;
    private ?int $soleTrunkId = null;
    private bool $soleTrunkLoaded = false;
    private int $soleLoadedAt = 0;
    private bool $attemptPrefetchOn = false;
    /** @var array<string, true> */
    private array $prefetchDup = [];
    /** @var array<string, int> */
    private array $prefetchAnswered = [];
    /** @var array<string, list<string>> */
    private array $prefetchOccurred = [];
    private ?\PDOStatement $legInsert = null;
    private bool $directMode = false;
    /** @var list<array{payload:array<string,mixed>,source:string}> */
    private array $directPayloads = [];
    /** @var list<array{table:string,maxId:int}> */
    private array $pendingAcks = [];
    /** @var array<string,int> */
    private array $lastIdCache = [];
    private ?PDO $maxAccPdo = null;
    private ?\PDOStatement $maxAccStmt = null;

    public function __construct(
        private PDO $portalDb,
        private OpensipsProvisioner $opensips,
    ) {
    }

    /** Seconds to wait so 401 then final ACC for the same Call-ID are both visible. */
    public const SETTLE_SECONDS = 0;
    /** SIP 401 with no later response is recorded immediately; a later final ACC replaces it. */
    public const CHALLENGE_HOLD_SECONDS = 0;

    /** @return int number of rows queued */
    public function import(int $limit = 200): int
    {
        if (!$this->opensips->enabled()) {
            return 0;
        }
        $os = $this->opensips->pdo();
        if ($os === null) {
            return 0;
        }
        $this->ensureStateTable();
        $limit = max(1, $limit);
        $queued = 0;
        $queued += $this->importTable($os, 'acc', $limit);
        // missed_calls duplicates acc for the same INVITE; skip those and keep missed-only calls.
        $queued += $this->importTable($os, 'missed_calls', $limit);
        return $queued;
    }

    /**
     * Pull ACC / missed_calls payloads without writing the ingest queue.
     * Cursor stays put until ackDirect(), so a crash retries the same rows as duplicates.
     *
     * @return list<array{payload:array<string,mixed>,source:string}>
     */
    public function pullDirect(int $limit = 200): array
    {
        $this->directMode = true;
        $this->directPayloads = [];
        $this->pendingAcks = [];
        try {
            $this->import($limit);
            return $this->directPayloads;
        } finally {
            $this->directMode = false;
        }
    }

    public function ackDirect(): void
    {
        foreach ($this->pendingAcks as $ack) {
            $this->setLastId($ack['table'], $ack['maxId']);
        }
        $this->pendingAcks = [];
        $this->directPayloads = [];
    }

    /** True when OpenSIPS has written ACC / missed_calls rows the importer has not consumed yet. */
    public function hasNewAccountingRows(): bool
    {
        if (!$this->opensips->enabled()) {
            return false;
        }
        $os = $this->opensips->pdo();
        if ($os === null) {
            return false;
        }
        $this->ensureStateTable();
        try {
            if ($this->maxAccStmt === null || $this->maxAccPdo !== $os) {
                $this->maxAccPdo = $os;
                $this->maxAccStmt = $os->prepare(
                    'SELECT (SELECT COALESCE(MAX(id),0) FROM acc) AS acc_max,
                            (SELECT COALESCE(MAX(id),0) FROM missed_calls) AS missed_max'
                );
            }
            $this->maxAccStmt->execute();
            $row = $this->maxAccStmt->fetch(PDO::FETCH_ASSOC) ?: [];
            $this->maxAccStmt->closeCursor();
            if ((int) ($row['acc_max'] ?? 0) > $this->lastId('acc')) {
                return true;
            }
            if ((int) ($row['missed_max'] ?? 0) > $this->lastId('missed_calls')) {
                return true;
            }
        } catch (\Throwable) {
            return true;
        }
        return false;
    }

    /**
     * Queue INVITEs that stopped at digest 401 with no later ACC/missed response.
     * Run once per worker cycle — the scan used to sit inside every import round and stall catch-up.
     */
    public function importHeldChallenges(int $limit = 200): int
    {
        if (!$this->opensips->enabled()) {
            return 0;
        }
        $os = $this->opensips->pdo();
        if ($os === null) {
            return 0;
        }
        $this->ensureStateTable();
        return $this->importStaleChallenges($os, max(1, $limit));
    }

    /**
     * One portal CDR per SIP Call-ID. Digest 401 is a challenge, not the call result,
     * when a later ACC/missed row exists. missed_calls copies of an ACC Call-ID are skipped.
     *
     * @param array<string,true> $finalCallIds Call-IDs that already have a non-401 response
     * @param array<string,true> $accCallIds Call-IDs present in acc (missed_calls import only)
     */
    public static function shouldQueueAccountingRow(
        string $table,
        int $sipCode,
        string $callid,
        int $ageSeconds,
        array $finalCallIds,
        array $accCallIds = [],
    ): bool {
        $callid = trim($callid);
        if ($callid === '') {
            return false;
        }
        if ($table === 'missed_calls' && isset($accCallIds[$callid])) {
            return false;
        }
        if ($sipCode === 401) {
            if (isset($finalCallIds[$callid])) {
                return false;
            }
            return $ageSeconds >= self::CHALLENGE_HOLD_SECONDS;
        }
        return true;
    }

    private function ensureStateTable(): void
    {
        if (self::$stateTableReady) {
            return;
        }
        $this->portalDb->exec(
            'CREATE TABLE IF NOT EXISTS opensips_acc_import_state (
                source_table VARCHAR(64) NOT NULL PRIMARY KEY,
                last_id BIGINT UNSIGNED NOT NULL DEFAULT 0,
                updated_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4'
        );
        self::$stateTableReady = true;
    }

    private function ensureAttemptLegsTable(): void
    {
        if (self::$attemptLegsReady) {
            return;
        }
        $this->portalDb->exec(
            'CREATE TABLE IF NOT EXISTS cdr_attempt_legs (
                id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
                sip_call_id VARCHAR(191) NOT NULL,
                cdr_id BIGINT UNSIGNED NULL,
                attempt_no SMALLINT UNSIGNED NOT NULL DEFAULT 1,
                carrier_trunk_id BIGINT UNSIGNED NULL,
                trunk_name VARCHAR(120) NULL,
                sip_code SMALLINT UNSIGNED NULL,
                sip_reason VARCHAR(190) NULL,
                disposition VARCHAR(32) NULL,
                occurred_at DATETIME(3) NULL,
                created_at DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
                KEY ix_leg_callid (sip_call_id),
                KEY ix_leg_cdr (cdr_id)
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4'
        );
        try {
            $this->portalDb->exec('ALTER TABLE cdr_attempt_legs ADD COLUMN occurred_at DATETIME(3) NULL AFTER disposition');
        } catch (\Throwable) {
            // column already exists
        }
        self::$attemptLegsReady = true;
    }

    private function lastId(string $table): int
    {
        if (isset($this->lastIdCache[$table])) {
            return $this->lastIdCache[$table];
        }
        $st = $this->portalDb->prepare('SELECT last_id FROM opensips_acc_import_state WHERE source_table = ?');
        $st->execute([$table]);
        $v = $st->fetchColumn();
        $id = $v === false ? 0 : (int) $v;
        $this->lastIdCache[$table] = $id;
        return $id;
    }

    private function setLastId(string $table, int $id): void
    {
        $st = $this->portalDb->prepare(
            'INSERT INTO opensips_acc_import_state (source_table, last_id) VALUES (?,?)
             ON DUPLICATE KEY UPDATE last_id = VALUES(last_id)'
        );
        $st->execute([$table, $id]);
        $this->lastIdCache[$table] = $id;
    }

    private function importTable(PDO $os, string $table, int $limit): int
    {
        $safe = str_replace('`', '', $table);
        if (!isset(self::$tableColumns[$safe])) {
            try {
                $cols = $os->query('SHOW COLUMNS FROM `' . $safe . '`')->fetchAll(PDO::FETCH_COLUMN);
                self::$tableColumns[$safe] = is_array($cols) ? array_values(array_map('strval', $cols)) : [];
            } catch (\Throwable) {
                self::$tableColumns[$safe] = [];
            }
        }
        $cols = self::$tableColumns[$safe];
        if ($cols === [] || !in_array('id', $cols, true) || !in_array('callid', $cols, true)) {
            return 0;
        }
        $last = $this->lastId($table);
        $sql = 'SELECT * FROM `' . str_replace('`', '', $table) . '` WHERE id > ? ORDER BY id ASC LIMIT ' . (int) $limit;
        try {
            $st = $os->prepare($sql);
            $st->execute([$last]);
            $rows = $st->fetchAll(PDO::FETCH_ASSOC) ?: [];
        } catch (\Throwable) {
            return 0;
        }
        if ($rows === []) {
            return 0;
        }

        $settled = [];
        $now = time();
        foreach ($rows as $row) {
            $age = $this->rowAgeSeconds($row, $now);
            if ($age < self::SETTLE_SECONDS) {
                break;
            }
            $settled[] = $row;
        }
        $rows = $settled;
        if ($rows === []) {
            return 0;
        }

        $callids = [];
        $needsFinalLookup = $table === 'missed_calls';
        foreach ($rows as $row) {
            $cid = trim((string) ($row['callid'] ?? ''));
            if ($cid !== '') {
                $callids[$cid] = $cid;
            }
            if ((int) ($row['sip_code'] ?? $row['sip_status'] ?? 0) === 401) {
                $needsFinalLookup = true;
            }
        }
        // 403/486/200 bursts do not need the 401 follow-up scan.
        $finalCallIds = $needsFinalLookup ? $this->callIdsWithFinalResponse($os, array_values($callids)) : [];
        $accCallIds = $table === 'missed_calls' ? $this->accCallIds($os, array_values($callids)) : [];
        $this->beginAttemptPrefetch(array_values($callids));

        $ins = $this->portalDb->prepare(
            'INSERT INTO cdr_ingest_queue (payload, source, status, attempts, created_at)
             VALUES (?, ?, \'pending\', 0, UTC_TIMESTAMP())'
        );
        $maxId = $last;
        $n = 0;
        $pending = [];
        $skipIds = [];
        try {
        foreach ($rows as $row) {
            $id = (int) ($row['id'] ?? 0);
            $rawCallid = trim((string) ($row['callid'] ?? ''));
            $rawCode = (int) ($row['sip_code'] ?? $row['sip_status'] ?? 0);
            $age = $this->rowAgeSeconds($row, $now);
            // Decide from ACC columns first so 401/missed copies skip the expensive mapRow lookups.
            if ($rawCallid !== '' && !self::shouldQueueAccountingRow($table, $rawCode, $rawCallid, $age, $finalCallIds, $accCallIds)) {
                $skipIds[] = $id;
                continue;
            }
            $payload = $this->mapRow($row, $table);
            if ($payload === null) {
                // Skip non-INVITE / closed / empty Call-ID rows so later INVITEs still import.
                error_log('[onswitchopensips] opensips acc skip id=' . $id . ' table=' . $table);
                $skipIds[] = $id;
                continue;
            }
            $sipCode = (int) ($payload['sip_response'] ?? 0);
            $callid = (string) ($payload['sip_call_id'] ?? '');
            if (!self::shouldQueueAccountingRow($table, $sipCode, $callid, $age, $finalCallIds, $accCallIds)) {
                $skipIds[] = $id;
                continue;
            }
            // Disabled SIP: consume ACC row but do not create portal CDR / reports.
            // Keep 402 No Balance / Reserve Restricted (and CAP/CLI) so Result filters can show N-B / R-R / UCAP / TCAP.
            if ($this->isDisabledSipPayload($payload)) {
                $skipIds[] = $id;
                continue;
            }
            $pending[] = ['id' => $id, 'payload' => $payload];
        }
        $queuedItems = [];
        if ($this->directMode) {
            $queuedItems = $pending;
        } elseif ($pending !== []) {
            $queuedItems = $this->queueImportedRows($pending, 'opensips_' . $table, $ins);
        }
        $legPayloads = [];
        foreach ($queuedItems as $item) {
            $legPayloads[] = $item['payload'];
            if ($this->directMode) {
                $this->directPayloads[] = ['payload' => $item['payload'], 'source' => 'opensips_' . $table];
            }
            $n++;
            if ($item['id'] > $maxId) {
                $maxId = $item['id'];
            }
        }
        $this->recordAttemptLegsBatch($legPayloads);
        $failedQueue = count($queuedItems) < count($pending);
        $stopAt = $failedQueue ? (int) ($pending[count($queuedItems)]['id'] ?? 0) : PHP_INT_MAX;
        foreach ($skipIds as $skipId) {
            if ($skipId < $stopAt && $skipId > $maxId) {
                $maxId = $skipId;
            }
        }
        if (!$failedQueue) {
            foreach ($rows as $row) {
                $id = (int) ($row['id'] ?? 0);
                if ($id > $maxId) {
                    $maxId = $id;
                }
            }
        }
        } finally {
            $this->endAttemptPrefetch();
        }
        if ($maxId > $last) {
            if ($this->directMode) {
                $this->pendingAcks[] = ['table' => $table, 'maxId' => $maxId];
            } else {
                $this->setLastId($table, $maxId);
            }
        }
        return $n;
    }

    /**
     * Record INVITEs that stopped at 401 (no retry / no later ACC) once the hold window passed.
     * The main cursor has already moved past those rows.
     */
    private function importStaleChallenges(PDO $os, int $limit): int
    {
        $limit = max(1, $limit);
        $queued = 0;
        foreach (['acc', 'missed_calls'] as $table) {
            $importLast = $this->lastId($table);
            if ($importLast <= 0) {
                continue;
            }
            $safe = str_replace('`', '', $table);
            $cursorKey = $table . '_401';
            $last401 = $this->staleChallengeCursor($os, $safe, $cursorKey);
            try {
                // Walk forward on PRIMARY id. The old 6-hour NOT EXISTS scan re-read ~200k
                // rows every import round and left portal CDRs minutes behind live ACC.
                $st = $os->prepare(
                    'SELECT * FROM `' . $safe . '`
                     WHERE id > ? AND id <= ? AND sip_code = \'401\'
                     ORDER BY id ASC LIMIT ' . $limit
                );
                $st->execute([$last401, $importLast]);
                $rows = $st->fetchAll(PDO::FETCH_ASSOC) ?: [];
            } catch (\Throwable) {
                continue;
            }
            if ($rows === []) {
                continue;
            }
            $now = time();
            $settled = [];
            foreach ($rows as $row) {
                if ($this->rowAgeSeconds($row, $now) < self::CHALLENGE_HOLD_SECONDS) {
                    break;
                }
                $settled[] = $row;
            }
            $rows = $settled;
            if ($rows === []) {
                continue;
            }
            $callids = [];
            foreach ($rows as $row) {
                $cid = trim((string) ($row['callid'] ?? ''));
                if ($cid !== '') {
                    $callids[$cid] = $cid;
                }
            }
            $finalCallIds = $this->callIdsWithFinalResponse($os, array_values($callids));
            $accCallIds = $table === 'missed_calls' ? $this->accCallIds($os, array_values($callids)) : [];
            $this->beginAttemptPrefetch(array_values($callids));
            $ins = $this->portalDb->prepare(
                'INSERT INTO cdr_ingest_queue (payload, source, status, attempts, created_at)
                 VALUES (?, ?, \'pending\', 0, UTC_TIMESTAMP())'
            );
            $maxId = $last401;
            try {
            foreach ($rows as $row) {
                $id = (int) ($row['id'] ?? 0);
                $payload = $this->mapRow($row, $table);
                if ($payload === null) {
                    if ($id > $maxId) {
                        $maxId = $id;
                    }
                    continue;
                }
                $callid = (string) ($payload['sip_call_id'] ?? '');
                if (!self::shouldQueueAccountingRow($table, 401, $callid, self::CHALLENGE_HOLD_SECONDS, $finalCallIds, $accCallIds)
                    || $this->portalCdrExistsForCallId($callid)
                    || $this->queueHasCallId($callid)
                    || $this->isDisabledSipPayload($payload)
                ) {
                    if ($id > $maxId) {
                        $maxId = $id;
                    }
                    continue;
                }
                $queuedOk = false;
                $lastErr = '';
                for ($attempt = 0; $attempt < 4; $attempt++) {
                    try {
                        $ins->execute([json_encode($payload, JSON_THROW_ON_ERROR), 'opensips_' . $table]);
                        $this->recordAttemptLeg($payload);
                        $queued++;
                        if ($id > $maxId) {
                            $maxId = $id;
                        }
                        $queuedOk = true;
                        break;
                    } catch (\Throwable $e) {
                        $lastErr = $e->getMessage();
                        if (!str_contains($lastErr, '1213') && !str_contains($lastErr, 'Deadlock')) {
                            break;
                        }
                        usleep(40_000 * ($attempt + 1));
                    }
                }
                if (!$queuedOk) {
                    error_log('[onswitchopensips] opensips 401 queue: ' . $lastErr);
                    break;
                }
            }
            } finally {
                $this->endAttemptPrefetch();
            }
            if ($maxId > $last401) {
                $this->setLastId($cursorKey, $maxId);
            }
        }
        return $queued;
    }

    /** First 401 cursor starts at the oldest accounting row in the last 6 hours. */
    private function staleChallengeCursor(PDO $os, string $table, string $cursorKey): int
    {
        $last = $this->lastId($cursorKey);
        if ($last > 0) {
            return $last;
        }
        try {
            $st = $os->query(
                'SELECT MIN(id) FROM `' . str_replace('`', '', $table) . '`
                 WHERE time >= DATE_SUB(UTC_TIMESTAMP(), INTERVAL 6 HOUR)'
            );
            $min = $st ? (int) $st->fetchColumn() : 0;
            if ($min > 1) {
                $this->setLastId($cursorKey, $min - 1);
                return $min - 1;
            }
        } catch (\Throwable) {
        }
        return 0;
    }

    /** @param array<string,mixed> $row */
    private function rowAgeSeconds(array $row, int $now): int
    {
        $raw = trim((string) ($row['time'] ?? $row['created'] ?? ''));
        if ($raw === '') {
            return self::CHALLENGE_HOLD_SECONDS;
        }
        $ts = strtotime($raw . ' UTC');
        if ($ts === false) {
            $ts = strtotime($raw);
        }
        if ($ts === false) {
            return self::CHALLENGE_HOLD_SECONDS;
        }
        return max(0, $now - $ts);
    }

    /**
     * @param list<string> $callids
     * @return array<string,true>
     */
    private function callIdsWithFinalResponse(PDO $os, array $callids): array
    {
        $out = [];
        foreach (['acc', 'missed_calls'] as $table) {
            foreach ($this->lookupCallIds($os, $table, $callids, true) as $cid) {
                $out[$cid] = true;
            }
        }
        return $out;
    }

    /**
     * @param list<string> $callids
     * @return array<string,true>
     */
    private function accCallIds(PDO $os, array $callids): array
    {
        $out = [];
        foreach ($this->lookupCallIds($os, 'acc', $callids, false) as $cid) {
            $out[$cid] = true;
        }
        return $out;
    }

    /**
     * @param list<string> $callids
     * @return list<string>
     */
    private function lookupCallIds(PDO $os, string $table, array $callids, bool $finalOnly): array
    {
        $callids = array_values(array_filter(array_map('strval', $callids), static fn ($v) => $v !== ''));
        if ($callids === []) {
            return [];
        }
        $safe = str_replace('`', '', $table);
        $found = [];
        foreach (array_chunk($callids, 200) as $chunk) {
            $ph = implode(',', array_fill(0, count($chunk), '?'));
            $sql = 'SELECT DISTINCT callid FROM `' . $safe . '` WHERE callid IN (' . $ph . ')';
            if ($finalOnly) {
                $sql .= ' AND CAST(sip_code AS UNSIGNED) <> 401';
            }
            try {
                $st = $os->prepare($sql);
                $st->execute($chunk);
                foreach ($st->fetchAll(PDO::FETCH_COLUMN) ?: [] as $cid) {
                    $cid = trim((string) $cid);
                    if ($cid !== '') {
                        $found[] = $cid;
                    }
                }
            } catch (\Throwable) {
            }
        }
        return $found;
    }

    private function portalCdrExistsForCallId(string $callid): bool
    {
        $callid = trim($callid);
        if ($callid === '') {
            return false;
        }
        try {
            $st = $this->portalDb->prepare('SELECT id FROM cdrs WHERE sip_call_id = ? LIMIT 1');
            $st->execute([mb_substr($callid, 0, 190)]);
            return $st->fetchColumn() !== false;
        } catch (\Throwable) {
            return false;
        }
    }

    private function queueHasCallId(string $callid): bool
    {
        $callid = trim($callid);
        if ($callid === '') {
            return false;
        }
        try {
            $st = $this->portalDb->prepare(
                "SELECT id FROM cdr_ingest_queue
                 WHERE status = 'pending'
                   AND JSON_UNQUOTE(JSON_EXTRACT(payload, '$.sip_call_id')) = ?
                 LIMIT 1"
            );
            $st->execute([mb_substr($callid, 0, 190)]);
            return $st->fetchColumn() !== false;
        } catch (\Throwable) {
            return false;
        }
    }

    /**
     * @param array<string,mixed> $row
     * @return array<string,mixed>|null
     */
    private function mapRow(array $row, string $table): ?array
    {
        $callid = trim((string) ($row['callid'] ?? ''));
        if ($callid === '') {
            return null;
        }
        $method = strtoupper((string) ($row['method'] ?? 'INVITE'));
        if ($method !== '' && $method !== 'INVITE') {
            return null;
        }
        $code = (int) ($row['sip_code'] ?? $row['sip_status'] ?? 0);
        $reason = trim((string) ($row['sip_reason'] ?? ''));
        // Closed: OpenSIPS rejects without ACC; if a row still appears, never ingest it.
        if (\Onswitchopensips\Support\CapBlockNote::isAccountClosed($reason)
            || ($code === 403 && str_contains(strtolower($reason), 'account closed'))) {
            return null;
        }

        $sipUser = self::cleanToken((string) ($row['src_user'] ?? ''));
        if ($sipUser === '') {
            $sipUser = self::cleanToken($this->userPart((string) ($row['from_uri'] ?? $row['caller_id'] ?? $row['from_user'] ?? '')));
        }

        // Prefer ACC.cli (presented CallerID). Fall back carefully — never treat SIP username as CLI.
        $cliRaw = self::cleanToken((string) ($row['cli'] ?? ''));
        $cli = self::cleanCallerId($cliRaw);
        // Custom hybrid ACC sometimes swaps fields: src_user=phone CLI, cli=SIP username
        if (
            $sipUser !== '' && $cli !== ''
            && self::looksLikePhone($sipUser) && self::looksLikeSipUser($cli)
        ) {
            $tmp = $sipUser;
            $sipUser = $cli;
            $cli = self::cleanCallerId($tmp);
        }
        // ACC bug (pre-os_cli): cli was still SIP username after display_name From rewrite
        if ($cli === '' || ($sipUser !== '' && strcasecmp($cli, $sipUser) === 0) || self::looksLikeSipUser($cli)) {
            $fromUri = (string) ($row['from_uri'] ?? $row['caller_id'] ?? '');
            // Eyebeam-style: "12138007000" <sip:owner@host> stored in some ACC builds
            if (preg_match('/"([+0-9]{8,30})"/', $fromUri, $m)) {
                $cli = self::cleanCallerId($m[1]);
            }
            if ($cli === '' || ($sipUser !== '' && strcasecmp($cli, $sipUser) === 0) || self::looksLikeSipUser($cli)) {
                $fromCli = self::cleanCallerId($this->userPart($fromUri));
                if ($fromCli !== '' && self::looksLikePhone($fromCli) && ($sipUser === '' || strcasecmp($fromCli, $sipUser) !== 0)) {
                    $cli = $fromCli;
                }
            }
        }
        if ($cli === '' || ($sipUser !== '' && strcasecmp($cli, $sipUser) === 0)) {
            // Older ACC rows stored presented CLI in src_user — keep digits for src display
            $maybeCli = self::cleanCallerId($sipUser);
            if ($maybeCli !== '' && self::looksLikePhone($maybeCli) && !self::looksLikeSipUser($sipUser)) {
                $cli = $maybeCli;
            }
        }

        $dst = self::cleanCallerId((string) ($row['dst_user'] ?? ''));
        if ($dst === '') {
            $dst = self::cleanCallerId($this->userPart((string) ($row['to_uri'] ?? $row['callee_id'] ?? $row['to_user'] ?? $row['ruri'] ?? '')));
        }

        $sourceIp = self::cleanToken((string) ($row['src_ip'] ?? $row['ip'] ?? ''));

        // Attribution username = SIP account; src = presented CallerID (or SIP user fallback)
        $username = null;
        if ($sipUser !== '' && $cli !== '' && $sipUser !== $cli) {
            $username = $sipUser; // ACC extras: src=SIP user, cli=CallerID
        } elseif ($sipUser !== '' && !self::looksLikePhone($sipUser)) {
            $username = $sipUser;
        } elseif ($sipUser !== '' && $this->sipUsernameExists($sipUser)) {
            $username = $sipUser; // numeric SIP usernames are valid
        }
        // ViciDial / IP ACL: From=CallerID and src_user empty or phone → resolve via REGISTER contact IP
        if ($username === null || (self::looksLikePhone((string) $username) && !$this->sipUsernameExists((string) $username))) {
            $byIp = $sourceIp !== '' ? $this->usernameBySourceIpCached($sourceIp) : null;
            if ($byIp !== null && $byIp !== '') {
                $username = $byIp;
            }
        }
        if ($username === null) {
            $username = $this->soleActiveSipUsername();
        }

        $src = $cli !== '' ? $cli : ($sipUser !== '' ? self::cleanCallerId($sipUser) : '');
        if ($src === '') {
            $src = $sipUser !== '' ? $sipUser : 'unknown';
        }
        // If username resolved and src was wrongly the SIP user, prefer CLI digits when present
        if ($username !== null && $src === $username && $cli !== '') {
            $src = $cli;
        }
        if ($dst === '' || !preg_match('/\d/', $dst)) {
            $dst = '0000000000';
        }

        $trunkId = self::trunkIdFromGw((string) ($row['gw'] ?? ''));
        if ($trunkId === null) {
            $trunkId = $this->soleActiveTrunkId();
        }

        $setup = $row['time'] ?? $row['created'] ?? $row['setuptime'] ?? gmdate('Y-m-d H:i:s');
        // OpenSIPS CDR: duration (seconds) + ms_duration (milliseconds). Prefer ms for billing.
        $accSec = max(0, (int) ($row['duration'] ?? 0));
        $accMs = max(0, (int) ($row['ms_duration'] ?? 0));
        if ($accMs <= 0 && $accSec > 0) {
            $accMs = $accSec * 1000;
        } elseif ($accMs > 0 && $accSec <= 0) {
            $accSec = (int) ceil($accMs / 1000);
        }
        // Delayed Bye SIP hold: ACC duration includes hold; "talk" is real customer talk
        // (seconds unless a large ms-style value was written into the extra).
        $talkRaw = (int) ($row['talk'] ?? 0);
        $talkMs = 0;
        if ($talkRaw > 0) {
            $talkMs = $talkRaw > 100000 ? $talkRaw : ($talkRaw * 1000);
        }
        $talkMs = max(0, min(172800000, $talkMs));
        $accMs = max(0, min(172800000, $accMs));
        $customerMs = $accMs;
        if ($talkMs > 0 && ($accMs <= 0 || $talkMs <= $accMs)) {
            $customerMs = $talkMs;
        }
        $carrierMs = $accMs > 0 ? $accMs : $customerMs;
        $duration = \Onswitchopensips\Services\Billing\RatingService::connectedSecondsFromMs($customerMs);
        if ($duration <= 0 && $accSec > 0 && $customerMs <= 0) {
            $duration = max(0, min(172800, $accSec));
        }
        $duration = max(0, min(172800, $duration));
        $carrierDuration = \Onswitchopensips\Services\Billing\RatingService::connectedSecondsFromMs($carrierMs);
        if ($carrierDuration <= 0) {
            $carrierDuration = $duration;
        }
        $carrierDuration = max(0, min(172800, $carrierDuration));
        $talk = $talkMs > 0 ? \Onswitchopensips\Services\Billing\RatingService::connectedSecondsFromMs($talkMs) : 0;

        $disposition = 'FAILED';
        $isSuspended = \Onswitchopensips\Support\CapBlockNote::isSuspended($reason)
            || ($code === 403 && str_contains(strtolower($reason), 'account suspended'));
        if ($isSuspended) {
            $disposition = 'SUSPENDED';
            if ($reason === '' || !\Onswitchopensips\Support\CapBlockNote::isSuspended($reason)) {
                $reason = 'Account Suspended';
            }
        } elseif ($table === 'missed_calls') {
            $disposition = $code === 486 ? 'BUSY' : ($code === 487 ? 'CANCELLED' : 'NO_ANSWER');
            if ($code >= 500 || $code === 404 || $code === 403 || $code === 503) {
                $disposition = 'FAILED';
            }
        } elseif ($code === 200 && $duration > 0) {
            $disposition = 'ANSWERED';
        } elseif ($code === 200 && $duration === 0 && $table === 'acc') {
            // Some ACC rows land with duration 0 briefly; still mark answered if sip 200
            $disposition = 'ANSWERED';
        } elseif ($code === 486) {
            $disposition = 'BUSY';
        } elseif ($code === 487) {
            $disposition = 'CANCELLED';
        } elseif ($code === 408 || $code === 480) {
            $disposition = 'NO_ANSWER';
        }
        if (stripos($reason, 'CC-CPS') !== false) {
            $disposition = 'CC-CPS limited';
            $reason = 'CC-CPS limited';
        }

        // Web dialer signals via nginx loopback ($si=127.0.0.1). Prefer portal web_client_ip /
        // ACC src_ip already rewritten by OpenSIPS from X-Onswitchopensips-Client-IP.
        $webIp = $this->webClientIpForUser($username);
        $fromLoopback = CallerIp::isLocalProxy($sourceIp);
        if ($fromLoopback && $webIp !== '') {
            $sourceIp = $webIp;
        } elseif ($webIp !== '' && CallerIp::usable($sourceIp) === '') {
            $sourceIp = $webIp;
        }

        [$mediaRequested, $mediaActual] = $this->mediaPoliciesForUser($username);
        // Webphone (nginx loopback) media is bridged; do not invent "direct" just because
        // sip_accounts.web_client_ip is stale from an earlier browser session.
        if ($fromLoopback) {
            // Browser dialer is always rtpengine-bridged; keep requested policy for record/relay.
            if (!in_array($mediaActual, ['relay', 'record'], true)) {
                $mediaActual = 'relay';
            }
        }
        $mediaPolicy = $mediaActual;
        $mediaIp = self::cleanToken((string) ($row['media_ip'] ?? ''));
        if (CallerIp::usable($mediaIp) === '') {
            $mediaIp = '';
        }
        $pub = trim((string) (\Onswitchopensips\App::config('app.integrations.opensips.public_ip', '') ?: ''));
        // Never keep switch public IP as "media" for a web dialer call.
        if ($mediaIp !== '' && $pub !== '' && $mediaIp === $pub && ($webIp !== '' || $fromLoopback)) {
            $mediaIp = '';
        }
        if ($mediaIp === '' && $mediaPolicy === 'direct') {
            $mediaIp = CallerIp::usable($sourceIp) !== '' ? $sourceIp : $webIp;
        }
        if ($mediaIp === '' && in_array($mediaPolicy, ['relay', 'record'], true) && $pub !== '') {
            $mediaIp = $pub;
        }

        $planPrefix = preg_replace('/\D+/', '', (string) ($row['pp'] ?? '')) ?? '';
        $payload = [
            'external_cdr_key' => 'osacc:' . $table . ':' . ($row['id'] ?? $callid),
            'sip_call_id' => mb_substr($callid, 0, 190),
            'src' => $src,
            'dst' => $dst,
            'username' => $username,
            'source_ip' => $sourceIp !== '' ? $sourceIp : null,
            'media_ip' => $mediaIp !== '' ? $mediaIp : null,
            'media_policy_requested' => $mediaRequested,
            'media_policy_actual' => $mediaActual,
            'setup_at' => is_string($setup) ? $setup : gmdate('Y-m-d H:i:s'),
            'end_at' => gmdate('Y-m-d H:i:s'),
            'duration' => $disposition === 'ANSWERED' ? max(0, $duration) : 0,
            'duration_ms' => $disposition === 'ANSWERED' ? max(0, $customerMs) : 0,
            'disposition' => $disposition,
            'sip_response' => $code > 0 ? $code : null,
            'failure_reason' => $reason !== '' ? mb_substr($reason, 0, 190) : ($code > 0 ? ('SIP ' . $code) : 'opensips_acc'),
        ];
        // Informational only — Recordings menu discovers WAVs from disk (no CDR scan/link).
        if ($disposition === 'ANSWERED' && $mediaActual === 'record') {
            $payload['recording_status'] = 'pending';
        }
        if ($planPrefix !== '') {
            $payload['plan_prefix'] = mb_substr($planPrefix, 0, 32);
        }
        if ($trunkId !== null) {
            $payload['carrier_trunk_id'] = $trunkId;
        }
        $codec = \Onswitchopensips\Support\SipTracePresenter::normalizeCodec(
            (string) ($row['codec'] ?? $row['os_codec'] ?? '')
        );
        $hang = \Onswitchopensips\Support\HangupSide::normalize(
            (string) ($row['hang'] ?? $row['os_hang'] ?? $row['hangup_initiator'] ?? '')
        );
        // Pre-answer CANCEL → user side when ACC hang was not stamped yet.
        if ($hang === null && $disposition === 'CANCELLED') {
            $hang = 'user';
        }
        if ($hang !== null) {
            $payload['hangup_initiator'] = $hang;
        }
        $traceNotes = [];
        if ($codec !== null && $codec !== '') {
            $payload['codec'] = mb_substr($codec, 0, 64);
            $traceNotes[] = 'Codec: ' . $codec;
        }
        $hangLine = \Onswitchopensips\Support\HangupSide::traceLine($hang);
        if ($hangLine !== null) {
            $traceNotes[] = $hangLine;
        }
        // Stamp Recording once into SIP Trace when media was record (ingest may refine).
        if ($disposition === 'ANSWERED' && $mediaActual === 'record') {
            $recDst = trim((string) $dst);
            $traceNotes[] = 'Recording: yes' . ($recDst !== '' ? ' · ' . $recDst : '');
        }
        if ($traceNotes !== []) {
            $payload['sip_trace'] = implode("\n", $traceNotes);
        }
        // When SIP Delayed Bye held the carrier leg, ACC duration > talk — use it for buy rating
        if ($disposition === 'ANSWERED' && $carrierDuration > $duration && $talk > 0) {
            $payload['duration_carrier'] = $carrierDuration;
            $payload['duration_carrier_ms'] = max(0, $carrierMs);
        } elseif ($disposition === 'ANSWERED' && $carrierMs > 0) {
            $payload['duration_carrier_ms'] = max(0, $carrierMs);
        }
        return $payload;
    }

    /**
     * @return array{0:string,1:string} [requested, actual]
     * requested stays "default" when the SIP user inherits Settings; actual is resolved.
     */
    private function mediaPoliciesForUser(?string $username): array
    {
        $u = trim((string) $username);
        $hit = $this->mediaPolicyCache[$u] ?? null;
        if (is_array($hit) && (time() - (int) $hit['at']) < 5) {
            return $hit['pair'];
        }
        $pair = $this->mediaPoliciesForUserUncached($username);
        $this->mediaPolicyCache[$u] = ['at' => time(), 'pair' => $pair];
        return $pair;
    }

    /**
     * @return array{0:string,1:string} [requested, actual]
     */
    private function mediaPoliciesForUserUncached(?string $username): array
    {
        $u = trim((string) $username);
        if ($u === '') {
            $actual = \Onswitchopensips\Support\MediaPolicy::resolve(null, $this->portalDb);
            return ['default', $actual];
        }
        try {
            $st = $this->portalDb->prepare('SELECT media_policy FROM sip_accounts WHERE username = ? LIMIT 1');
            $st->execute([$u]);
            $stored = $st->fetchColumn();
            $storedStr = is_string($stored) || $stored === null ? $stored : (string) $stored;
            $actual = \Onswitchopensips\Support\MediaPolicy::resolve(
                isset($storedStr) ? (string) $storedStr : null,
                $this->portalDb
            );
            if (\Onswitchopensips\Support\MediaPolicy::isDefault($storedStr !== null ? (string) $storedStr : null)) {
                return ['default', $actual];
            }
            $mp = strtolower(trim((string) $storedStr));
            if (in_array($mp, ['direct', 'relay', 'record'], true)) {
                return [$mp, $mp];
            }
            return ['default', $actual];
        } catch (\Throwable) {
        }
        $actual = \Onswitchopensips\Support\MediaPolicy::resolve(null, $this->portalDb);
        return ['default', $actual];
    }

    /** Last browser IP recorded when the user opened /webphone (DialerController). */
    private function webClientIpForUser(?string $username): string
    {
        $u = trim((string) $username);
        if ($u === '') {
            return '';
        }
        $hit = $this->webClientIpCache[$u] ?? null;
        if (is_array($hit) && (time() - (int) $hit['at']) < 2) {
            return $hit['ip'];
        }
        $ip = $this->webClientIpForUserUncached($u);
        $this->webClientIpCache[$u] = ['at' => time(), 'ip' => $ip];
        return $ip;
    }

    private function webClientIpForUserUncached(string $u): string
    {
        try {
            $st = $this->portalDb->prepare(
                'SELECT web_client_ip FROM sip_accounts WHERE username = ? AND web_client_ip IS NOT NULL LIMIT 1'
            );
            $st->execute([$u]);
            return CallerIp::usable((string) ($st->fetchColumn() ?: ''));
        } catch (\Throwable) {
            return '';
        }
    }

    /**
     * @param list<array{id:int,payload:array<string,mixed>}> $items
     * @return list<array{id:int,payload:array<string,mixed>}>
     */
    private function queueImportedRows(array $items, string $source, \PDOStatement $ins): array
    {
        if ($items === []) {
            return [];
        }
        $queued = [];
        for ($attempt = 0; $attempt < 4; $attempt++) {
            try {
                $ph = [];
                $vals = [];
                foreach ($items as $item) {
                    $ph[] = '(?, ?, \'pending\', 0, UTC_TIMESTAMP())';
                    $vals[] = json_encode($item['payload'], JSON_THROW_ON_ERROR);
                    $vals[] = $source;
                }
                $this->portalDb->prepare(
                    'INSERT INTO cdr_ingest_queue (payload, source, status, attempts, created_at) VALUES ' . implode(',', $ph)
                )->execute($vals);
                return $items;
            } catch (\Throwable $e) {
                $msg = $e->getMessage();
                if (!str_contains($msg, '1213') && !str_contains($msg, 'Deadlock')) {
                    break;
                }
                usleep(40_000 * ($attempt + 1));
            }
        }
        foreach ($items as $item) {
            $queuedOk = false;
            $lastErr = '';
            for ($attempt = 0; $attempt < 4; $attempt++) {
                try {
                    $ins->execute([json_encode($item['payload'], JSON_THROW_ON_ERROR), $source]);
                    $queued[] = $item;
                    $queuedOk = true;
                    break;
                } catch (\Throwable $e) {
                    $lastErr = $e->getMessage();
                    if (!str_contains($lastErr, '1213') && !str_contains($lastErr, 'Deadlock')) {
                        break;
                    }
                    usleep(40_000 * ($attempt + 1));
                }
            }
            if (!$queuedOk) {
                error_log('[onswitchopensips] opensips acc queue: ' . $lastErr);
                break;
            }
        }
        return $queued;
    }

    /**
     * @param list<string> $callids
     */
    private function beginAttemptPrefetch(array $callids): void
    {
        $this->attemptPrefetchOn = true;
        $this->prefetchDup = [];
        $this->prefetchAnswered = [];
        $this->prefetchOccurred = [];
        $callids = array_values(array_filter(array_map(static fn ($v) => mb_substr(trim((string) $v), 0, 190), $callids), static fn ($v) => $v !== ''));
        if ($callids === []) {
            return;
        }
        try {
            $this->ensureAttemptLegsTable();
            foreach (array_chunk($callids, 200) as $chunk) {
                $ph = implode(',', array_fill(0, count($chunk), '?'));
                $st = $this->portalDb->prepare(
                    'SELECT sip_call_id, IFNULL(carrier_trunk_id,0), IFNULL(sip_code,0), IFNULL(disposition,\'\'),
                            COALESCE(occurred_at, created_at)
                     FROM cdr_attempt_legs WHERE sip_call_id IN (' . $ph . ')'
                );
                $st->execute($chunk);
                foreach ($st->fetchAll(PDO::FETCH_NUM) ?: [] as $row) {
                    $cid = (string) $row[0];
                    $this->prefetchDup[$cid . "\0" . (int) $row[1] . "\0" . (int) $row[2] . "\0" . (string) $row[3]] = true;
                    $this->prefetchOccurred[$cid][] = (string) $row[4];
                }
                $ans = $this->portalDb->prepare(
                    "SELECT sip_call_id, id FROM cdrs
                     WHERE disposition = 'ANSWERED' AND sip_call_id IN (" . $ph . ')
                     ORDER BY id ASC'
                );
                $ans->execute($chunk);
                foreach ($ans->fetchAll(PDO::FETCH_NUM) ?: [] as $row) {
                    $this->prefetchAnswered[(string) $row[0]] = (int) $row[1];
                }
            }
        } catch (\Throwable) {
            $this->attemptPrefetchOn = false;
        }
    }

    private function endAttemptPrefetch(): void
    {
        $this->attemptPrefetchOn = false;
        $this->prefetchDup = [];
        $this->prefetchAnswered = [];
        $this->prefetchOccurred = [];
    }

    private function legInsert(): \PDOStatement
    {
        return $this->legInsert ??= $this->portalDb->prepare(
            'INSERT INTO cdr_attempt_legs
                (sip_call_id, cdr_id, attempt_no, carrier_trunk_id, trunk_name, sip_code, sip_reason, disposition, occurred_at)
             VALUES (?,?,?,?,?,?,?,?,?)'
        );
    }

    /**
     * @param list<array<string,mixed>> $payloads
     */
    private function recordAttemptLegsBatch(array $payloads): void
    {
        if ($payloads === []) {
            return;
        }
        $rows = [];
        $renumber = [];
        foreach ($payloads as $payload) {
            $built = $this->buildAttemptLegRow($payload);
            if ($built === null) {
                continue;
            }
            $rows[] = $built['row'];
            if ($built['renumber']) {
                $renumber[$built['row'][0]] = true;
            }
        }
        if ($rows === []) {
            return;
        }
        try {
            foreach (array_chunk($rows, 200) as $chunk) {
                $ph = implode(',', array_fill(0, count($chunk), '(?,?,?,?,?,?,?,?,?)'));
                $vals = [];
                foreach ($chunk as $row) {
                    foreach ($row as $v) {
                        $vals[] = $v;
                    }
                }
                $this->portalDb->prepare(
                    'INSERT INTO cdr_attempt_legs
                        (sip_call_id, cdr_id, attempt_no, carrier_trunk_id, trunk_name, sip_code, sip_reason, disposition, occurred_at)
                     VALUES ' . $ph
                )->execute($vals);
            }
            foreach (array_keys($renumber) as $cid) {
                $this->renumberAttemptLegs((string) $cid);
            }
        } catch (\Throwable $e) {
            error_log('[onswitchopensips] attempt leg batch: ' . $e->getMessage());
            foreach ($payloads as $payload) {
                $this->recordAttemptLeg($payload);
            }
        }
    }

    /**
     * @param array<string,mixed> $payload
     * @return array{row:list<mixed>,renumber:bool}|null
     */
    private function buildAttemptLegRow(array $payload): ?array
    {
        $callid = (string) ($payload['sip_call_id'] ?? '');
        if ($callid === '') {
            return null;
        }
        try {
            $this->ensureAttemptLegsTable();
            $trunkId = isset($payload['carrier_trunk_id']) ? (int) $payload['carrier_trunk_id'] : null;
            $trunkName = null;
            if ($trunkId !== null && $trunkId > 0) {
                if (!array_key_exists($trunkId, $this->trunkNameCache)) {
                    $st = $this->portalDb->prepare('SELECT name FROM carrier_trunks WHERE id = ?');
                    $st->execute([$trunkId]);
                    $this->trunkNameCache[$trunkId] = ($v = $st->fetchColumn()) !== false ? (string) $v : null;
                }
                $trunkName = $this->trunkNameCache[$trunkId];
            }
            $sipCode = isset($payload['sip_response']) ? (int) $payload['sip_response'] : null;
            $reason = isset($payload['failure_reason']) ? mb_substr((string) $payload['failure_reason'], 0, 190) : null;
            $disp = (string) ($payload['disposition'] ?? '');
            $occurred = (string) ($payload['setup_at'] ?? '');
            if ($occurred === '' || !preg_match('/^\d{4}-\d{2}-\d{2}/', $occurred)) {
                $occurred = gmdate('Y-m-d H:i:s');
            }
            $cid = mb_substr($callid, 0, 190);
            $dupKey = $cid . "\0" . (int) ($trunkId ?? 0) . "\0" . (int) ($sipCode ?? 0) . "\0" . $disp;
            if ($this->attemptPrefetchOn) {
                if (isset($this->prefetchDup[$dupKey])) {
                    return null;
                }
            } else {
                $dup = $this->portalDb->prepare(
                    'SELECT id FROM cdr_attempt_legs
                     WHERE sip_call_id = ? AND IFNULL(carrier_trunk_id,0) = ? AND IFNULL(sip_code,0) = ?
                       AND IFNULL(disposition,\'\') = ?
                     LIMIT 1'
                );
                $dup->execute([$cid, (int) ($trunkId ?? 0), (int) ($sipCode ?? 0), $disp]);
                if ($dup->fetchColumn()) {
                    return null;
                }
            }
            $cdrId = null;
            if ($this->attemptPrefetchOn) {
                $cdrId = $this->prefetchAnswered[$cid] ?? null;
            } else {
                $find = $this->portalDb->prepare(
                    "SELECT id FROM cdrs WHERE sip_call_id = ? AND disposition = 'ANSWERED' ORDER BY id DESC LIMIT 1"
                );
                $find->execute([$cid]);
                $found = $find->fetchColumn();
                if ($found !== false) {
                    $cdrId = (int) $found;
                }
            }
            if ($this->attemptPrefetchOn) {
                $attemptNo = 1;
                foreach ($this->prefetchOccurred[$cid] ?? [] as $prevAt) {
                    if ($prevAt <= $occurred) {
                        $attemptNo++;
                    }
                }
                $this->prefetchDup[$dupKey] = true;
                $this->prefetchOccurred[$cid][] = $occurred;
                $legCount = count($this->prefetchOccurred[$cid]);
            } else {
                $cnt = $this->portalDb->prepare(
                    'SELECT COUNT(*) FROM cdr_attempt_legs
                     WHERE sip_call_id = ? AND COALESCE(occurred_at, created_at) <= ?'
                );
                $cnt->execute([$cid, $occurred]);
                $attemptNo = (int) $cnt->fetchColumn() + 1;
                $legCount = $attemptNo;
            }
            return [
                'row' => [$cid, $cdrId, $attemptNo, $trunkId, $trunkName, $sipCode, $reason, $disp, $occurred],
                'renumber' => $legCount > 1,
            ];
        } catch (\Throwable $e) {
            error_log('[onswitchopensips] attempt leg: ' . $e->getMessage());
            return null;
        }
    }

    /** @param array<string,mixed> $payload */
    private function recordAttemptLeg(array $payload): void
    {
        $callid = (string) ($payload['sip_call_id'] ?? '');
        if ($callid === '') {
            return;
        }
        try {
            $this->ensureAttemptLegsTable();
            $trunkId = isset($payload['carrier_trunk_id']) ? (int) $payload['carrier_trunk_id'] : null;
            $trunkName = null;
            if ($trunkId !== null && $trunkId > 0) {
                if (!array_key_exists($trunkId, $this->trunkNameCache)) {
                    $st = $this->portalDb->prepare('SELECT name FROM carrier_trunks WHERE id = ?');
                    $st->execute([$trunkId]);
                    $this->trunkNameCache[$trunkId] = ($v = $st->fetchColumn()) !== false ? (string) $v : null;
                }
                $trunkName = $this->trunkNameCache[$trunkId];
            }
            $sipCode = isset($payload['sip_response']) ? (int) $payload['sip_response'] : null;
            $reason = isset($payload['failure_reason']) ? mb_substr((string) $payload['failure_reason'], 0, 190) : null;
            $disp = (string) ($payload['disposition'] ?? '');
            $occurred = (string) ($payload['setup_at'] ?? '');
            if ($occurred === '' || !preg_match('/^\d{4}-\d{2}-\d{2}/', $occurred)) {
                $occurred = gmdate('Y-m-d H:i:s');
            }
            $cid = mb_substr($callid, 0, 190);
            $dupKey = $cid . "\0" . (int) ($trunkId ?? 0) . "\0" . (int) ($sipCode ?? 0) . "\0" . $disp;
            // Skip exact duplicates (ACC + missed can re-queue the same attempt).
            if ($this->attemptPrefetchOn) {
                if (isset($this->prefetchDup[$dupKey])) {
                    return;
                }
            } else {
                $dup = $this->portalDb->prepare(
                    'SELECT id FROM cdr_attempt_legs
                     WHERE sip_call_id = ? AND IFNULL(carrier_trunk_id,0) = ? AND IFNULL(sip_code,0) = ?
                       AND IFNULL(disposition,\'\') = ?
                     LIMIT 1'
                );
                $dup->execute([$cid, (int) ($trunkId ?? 0), (int) ($sipCode ?? 0), $disp]);
                if ($dup->fetchColumn()) {
                    return;
                }
            }
            // Prefer binding to the answered CDR for this Call-ID when it already exists.
            $cdrId = null;
            if ($this->attemptPrefetchOn) {
                $cdrId = $this->prefetchAnswered[$cid] ?? null;
            } else {
                $find = $this->portalDb->prepare(
                    "SELECT id FROM cdrs WHERE sip_call_id = ? AND disposition = 'ANSWERED' ORDER BY id DESC LIMIT 1"
                );
                $find->execute([$cid]);
                $found = $find->fetchColumn();
                if ($found !== false) {
                    $cdrId = (int) $found;
                }
            }
            // Chronological attempt number from SIP time (not import order).
            if ($this->attemptPrefetchOn) {
                $attemptNo = 1;
                foreach ($this->prefetchOccurred[$cid] ?? [] as $prevAt) {
                    if ($prevAt <= $occurred) {
                        $attemptNo++;
                    }
                }
            } else {
                $cnt = $this->portalDb->prepare(
                    'SELECT COUNT(*) FROM cdr_attempt_legs
                     WHERE sip_call_id = ? AND COALESCE(occurred_at, created_at) <= ?'
                );
                $cnt->execute([$cid, $occurred]);
                $attemptNo = (int) $cnt->fetchColumn() + 1;
            }
            $this->legInsert()->execute([
                $cid,
                $cdrId,
                $attemptNo,
                $trunkId,
                $trunkName,
                $sipCode,
                $reason,
                $disp,
                $occurred,
            ]);
            if ($this->attemptPrefetchOn) {
                $this->prefetchDup[$dupKey] = true;
                $this->prefetchOccurred[$cid][] = $occurred;
                $legCount = count($this->prefetchOccurred[$cid]);
            } else {
                $legCnt = $this->portalDb->prepare('SELECT COUNT(*) FROM cdr_attempt_legs WHERE sip_call_id = ?');
                $legCnt->execute([$cid]);
                $legCount = (int) $legCnt->fetchColumn();
            }
            // Renumber only when this Call-ID has multiple legs (failover path).
            if ($legCount > 1) {
                $this->renumberAttemptLegs($cid);
            }
        } catch (\Throwable $e) {
            error_log('[onswitchopensips] attempt leg: ' . $e->getMessage());
        }
    }

    private function renumberAttemptLegs(string $callid): void
    {
        try {
            $st = $this->portalDb->prepare(
                'SELECT id FROM cdr_attempt_legs WHERE sip_call_id = ?
                 ORDER BY COALESCE(occurred_at, created_at) ASC,
                   CASE
                     WHEN IFNULL(sip_code,0) >= 400 THEN 0
                     WHEN UPPER(IFNULL(disposition,\'\')) IN (\'FAILED\',\'NO_ANSWER\',\'BUSY\',\'CANCELLED\',\'CAP\') THEN 0
                     WHEN IFNULL(sip_code,0) = 200 OR UPPER(IFNULL(disposition,\'\')) = \'ANSWERED\' THEN 2
                     ELSE 1 END ASC,
                   id ASC'
            );
            $st->execute([$callid]);
            $ids = $st->fetchAll(PDO::FETCH_COLUMN) ?: [];
            if (count($ids) <= 1) {
                return;
            }
            $n = 0;
            $upd = $this->portalDb->prepare('UPDATE cdr_attempt_legs SET attempt_no = ? WHERE id = ?');
            foreach ($ids as $id) {
                $n++;
                $upd->execute([$n, (int) $id]);
            }
        } catch (\Throwable) {
        }
    }

    private function usernameBySourceIpCached(string $ip): ?string
    {
        if (!array_key_exists($ip, $this->ipUserCache)) {
            $this->ipUserCache[$ip] = $this->opensips->usernameBySourceIp($ip);
        }
        return $this->ipUserCache[$ip];
    }

    private function sipUsernameExists(string $username): bool
    {
        if (array_key_exists($username, $this->sipExistsCache)) {
            return $this->sipExistsCache[$username];
        }
        try {
            $st = $this->portalDb->prepare('SELECT 1 FROM sip_accounts WHERE username = ? LIMIT 1');
            $st->execute([$username]);
            $ok = (bool) $st->fetchColumn();
        } catch (\Throwable) {
            $ok = false;
        }
        $this->sipExistsCache[$username] = $ok;
        return $ok;
    }

    /** @param array<string,mixed> $payload */
    private function isDisabledSipPayload(array $payload): bool
    {
        $u = trim((string) ($payload['sip_username'] ?? $payload['username'] ?? ''));
        if ($u === '') {
            $u = self::userPart((string) ($payload['src'] ?? ''));
        }
        if ($u === '') {
            return false;
        }
        if (array_key_exists($u, $this->sipDisabledCache)) {
            return $this->sipDisabledCache[$u];
        }
        try {
            $st = $this->portalDb->prepare("SELECT status FROM sip_accounts WHERE username = ? LIMIT 1");
            $st->execute([$u]);
            $status = $st->fetchColumn();
            $disabled = $status !== false && strtolower((string) $status) !== 'active';
        } catch (\Throwable) {
            $disabled = false;
        }
        $this->sipDisabledCache[$u] = $disabled;
        return $disabled;
    }

    private function refreshSoleCaches(): void
    {
        if ($this->soleLoadedAt > 0 && (time() - $this->soleLoadedAt) < 5) {
            return;
        }
        $this->soleSipLoaded = false;
        $this->soleTrunkLoaded = false;
        $this->soleLoadedAt = time();
    }

    private function soleActiveSipUsername(): ?string
    {
        $this->refreshSoleCaches();
        if ($this->soleSipLoaded) {
            return $this->soleSipUsername;
        }
        try {
            $st = $this->portalDb->query("SELECT username FROM sip_accounts WHERE status = 'active' LIMIT 2");
            $rows = $st ? ($st->fetchAll(PDO::FETCH_COLUMN) ?: []) : [];
            $this->soleSipUsername = count($rows) === 1 ? (string) $rows[0] : null;
        } catch (\Throwable) {
            $this->soleSipUsername = null;
        }
        $this->soleSipLoaded = true;
        return $this->soleSipUsername;
    }

    private function soleActiveTrunkId(): ?int
    {
        $this->refreshSoleCaches();
        if ($this->soleTrunkLoaded) {
            return $this->soleTrunkId;
        }
        try {
            $st = $this->portalDb->query("SELECT id FROM carrier_trunks WHERE status = 'active' LIMIT 2");
            $rows = $st ? ($st->fetchAll(PDO::FETCH_COLUMN) ?: []) : [];
            $this->soleTrunkId = count($rows) === 1 ? (int) $rows[0] : null;
        } catch (\Throwable) {
            $this->soleTrunkId = null;
        }
        $this->soleTrunkLoaded = true;
        return $this->soleTrunkId;
    }

    private function userPart(string $uri): string
    {
        $uri = trim($uri);
        if ($uri === '') {
            return '';
        }
        if (preg_match('#sip:([^@;>]+)@#i', $uri, $m)) {
            return $m[1];
        }
        if (preg_match('#^([^@;:\s]+)#', $uri, $m)) {
            return $m[1];
        }
        return '';
    }

    /** Strip Eyebeam-style quotes / whitespace from a SIP user or token. */
    public static function cleanToken(string $v): string
    {
        $v = trim($v);
        if ($v === '' || strcasecmp($v, 'null') === 0) {
            return '';
        }
        return trim($v, " \t\"'");
    }

    /** Digits/+ only for presented CallerID / destination. */
    public static function cleanCallerId(string $v): string
    {
        $v = self::cleanToken($v);
        if ($v === '') {
            return '';
        }
        $digits = preg_replace('/[^0-9+]/', '', $v) ?? '';
        return $digits;
    }

    public static function looksLikePhone(string $v): bool
    {
        return (bool) preg_match('/^[+]?[0-9]{8,30}$/', $v);
    }

    public static function looksLikeSipUser(string $v): bool
    {
        $v = self::cleanToken($v);
        return $v !== '' && !self::looksLikePhone($v);
    }

    /** Parse drouting gwid T{id} → trunk id. */
    public static function trunkIdFromGw(string $gw): ?int
    {
        $gw = self::cleanToken($gw);
        if ($gw === '') {
            return null;
        }
        if (preg_match('/^T(\d+)$/i', $gw, $m)) {
            return (int) $m[1];
        }
        if (ctype_digit($gw)) {
            return (int) $gw;
        }
        return null;
    }
}
