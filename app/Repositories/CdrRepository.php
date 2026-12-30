<?php

declare(strict_types=1);

namespace Onswitchopensips\Repositories;

use PDO;

/**
 * cdrs.customer_charge / carrier_cost are TOTALS (usage + connect fee); *_connect_fee hold the fee component.
 */
final class CdrRepository extends BaseRepository
{
    public const COLUMNS = [
        'uuid', 'source_system', 'external_cdr_key', 'sip_call_id', 'reseller_id', 'customer_id', 'customer_name', 'sip_account_id', 'sip_username', 'ip_endpoint_id',
        'src', 'dst_raw', 'dst_normalized', 'dst_prefix', 'plan_prefix', 'carrier_id', 'carrier_name', 'carrier_trunk_id', 'trunk_name', 'routing_rule_id',
        'setup_at', 'answer_at', 'end_at', 'duration_actual', 'duration_ms', 'duration_carrier_ms',
        'duration_billable_customer', 'duration_billable_carrier',
        'customer_rate', 'customer_rate_inter', 'carrier_rate', 'carrier_rate_inter',
        'customer_initial', 'customer_subsequent', 'customer_additional_time',
        'carrier_initial', 'carrier_subsequent', 'carrier_additional_time',
        'customer_charge', 'carrier_cost', 'customer_connect_fee', 'carrier_connect_fee', 'gross_margin',
        'customer_rate_plan_version_id', 'carrier_tariff_version_id', 'sip_response', 'disposition',
        'direction', 'hangup_initiator', 'hangup_cause', 'failure_reason', 'sip_trace',
        'source_ip', 'media_ip',
        'media_policy_requested', 'media_policy_actual', 'codec', 'recording_status', 'fraud_status', 'fraud_event_id',
        'settlement_status', 'rating_source', 'rated_at', 'rating_discrepancy', 'cgrates_cost', 'currency', 'is_demo',
    ];

    public function __construct(PDO $pdo)
    {
        parent::__construct($pdo, 'cdrs', self::COLUMNS, 'owned', ['src', 'dst_raw', 'dst_normalized', 'sip_call_id'],
            ['id', 'setup_at', 'duration_actual', 'customer_charge', 'carrier_cost', 'disposition']);
        $this->ensurePlanPrefixColumn();
        $this->ensureIntraInterColumns();
        $this->ensureDurationMsColumns();
        $this->ensureCodecColumn();
        (new \Onswitchopensips\Services\Cdr\CdrIdentityService($pdo))->ensureColumns();
    }

    private function ensureCodecColumn(): void
    {
        static $done = false;
        if ($done) {
            return;
        }
        $done = true;
        try {
            $this->pdo->query('SELECT codec FROM cdrs LIMIT 0');
        } catch (\Throwable) {
            try {
                $this->pdo->exec('ALTER TABLE cdrs ADD COLUMN codec VARCHAR(64) NULL AFTER media_policy_actual');
            } catch (\Throwable) {
            }
        }
    }

    private function ensureDurationMsColumns(): void
    {
        static $done = false;
        if ($done) {
            return;
        }
        $done = true;
        try {
            $this->pdo->query('SELECT duration_ms, duration_carrier_ms FROM cdrs LIMIT 0');
        } catch (\Throwable) {
            foreach ([
                'ALTER TABLE cdrs ADD COLUMN duration_ms INT UNSIGNED NULL DEFAULT NULL AFTER duration_actual',
                'ALTER TABLE cdrs ADD COLUMN duration_carrier_ms INT UNSIGNED NULL DEFAULT NULL AFTER duration_ms',
            ] as $sql) {
                try {
                    $this->pdo->exec($sql);
                } catch (\Throwable) {
                }
            }
        }
    }

    private function ensurePlanPrefixColumn(): void
    {
        static $done = false;
        if ($done) {
            return;
        }
        $done = true;
        try {
            $this->pdo->query('SELECT plan_prefix FROM cdrs LIMIT 0');
        } catch (\Throwable) {
            try {
                $this->pdo->exec('ALTER TABLE cdrs ADD COLUMN plan_prefix VARCHAR(32) NULL AFTER dst_prefix');
            } catch (\Throwable) {
            }
        }
    }

    private function ensureIntraInterColumns(): void
    {
        static $done = false;
        if ($done) {
            return;
        }
        $done = true;
        try {
            $this->pdo->query('SELECT customer_rate_inter, carrier_rate_inter, customer_additional_time, carrier_additional_time FROM cdrs LIMIT 0');
        } catch (\Throwable) {
            foreach ([
                'ALTER TABLE cdrs ADD COLUMN customer_rate_inter DECIMAL(18,8) NULL AFTER customer_rate',
                'ALTER TABLE cdrs ADD COLUMN carrier_rate_inter DECIMAL(18,8) NULL AFTER carrier_rate',
                'ALTER TABLE cdrs ADD COLUMN customer_additional_time SMALLINT UNSIGNED NULL AFTER customer_subsequent',
                'ALTER TABLE cdrs ADD COLUMN carrier_additional_time SMALLINT UNSIGNED NULL AFTER carrier_subsequent',
            ] as $sql) {
                try {
                    $this->pdo->exec($sql);
                } catch (\Throwable) {
                }
            }
        }
    }

    public function findIdByKey(string $key): ?int
    {
        $st = $this->pdo->prepare('SELECT id FROM cdrs WHERE external_cdr_key = ? LIMIT 1');
        $st->execute([$key]);
        $v = $st->fetchColumn();
        return $v === false ? null : (int) $v;
    }

    /**
     * Insert many CDR rows in a few multi-value statements.
     *
     * @param list<array<string,mixed>> $rows
     * @return array<string,int> external_cdr_key => id
     */
    public function insertMany(array $rows): array
    {
        if ($rows === []) {
            return [];
        }
        $ids = [];
        foreach (array_chunk($rows, 200) as $chunk) {
            $prepared = [];
            $colSet = [];
            foreach ($chunk as $row) {
                $data = $this->only($row);
                if ($data === []) {
                    throw new \InvalidArgumentException('No writable columns supplied');
                }
                $prepared[] = $data;
                foreach (array_keys($data) as $col) {
                    $colSet[$col] = true;
                }
            }
            $ordered = [];
            foreach (self::COLUMNS as $col) {
                if (isset($colSet[$col])) {
                    $ordered[] = $col;
                }
            }
            $ph = '(' . implode(',', array_fill(0, count($ordered), '?')) . ')';
            $sql = 'INSERT INTO `cdrs` (`' . implode('`,`', $ordered) . '`) VALUES '
                . implode(',', array_fill(0, count($prepared), $ph));
            $vals = [];
            $keys = [];
            foreach ($prepared as $data) {
                foreach ($ordered as $col) {
                    $vals[] = array_key_exists($col, $data) ? $data[$col] : null;
                }
                $keys[] = (string) ($data['external_cdr_key'] ?? '');
            }
            $this->pdo->prepare($sql)->execute($vals);
            $lookup = array_values(array_filter($keys, static fn ($k) => $k !== ''));
            if ($lookup === []) {
                throw new \RuntimeException('CDR batch insert missing external_cdr_key');
            }
            $in = implode(',', array_fill(0, count($lookup), '?'));
            $st = $this->pdo->prepare('SELECT id, external_cdr_key FROM cdrs WHERE external_cdr_key IN (' . $in . ')');
            $st->execute($lookup);
            foreach ($st->fetchAll(PDO::FETCH_ASSOC) ?: [] as $found) {
                $ids[(string) $found['external_cdr_key']] = (int) $found['id'];
            }
        }
        foreach ($rows as $row) {
            $key = (string) ($row['external_cdr_key'] ?? '');
            if ($key === '' || !isset($ids[$key])) {
                throw new \RuntimeException('CDR batch insert did not return id for ' . $key);
            }
        }
        return $ids;
    }
}
