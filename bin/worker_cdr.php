<?php

declare(strict_types=1);

/**
 * CDR ingest worker. Sources:
 *   1. table cdr_ingest_queue (status=pending, JSON payload)
 *   2. spool files storage/cdr_spool/*.json (one object or an array of objects)
 * Idempotent: retries/duplicates never double charge (unique external_cdr_key + ledger idempotency key).
 *
 * Commit batching: rate several CDRs then one MySQL transaction for CDR+ledger+prepaid+carrier.
 * Same maths as single ingest. Set system_settings cdr_ingest_commit_batch=1 to disable batching.
 *
 *   php bin/worker_cdr.php            process once and exit (use Windows Task Scheduler / cron)
 *   php bin/worker_cdr.php --loop     import as soon as OpenSIPS writes acc / missed_calls
 *   php bin/worker_cdr.php --limit=400
 *   php bin/worker_cdr.php --loop --no-import     drain queue only
 *   php bin/worker_cdr.php --loop --import-only   ACC → queue only
 */

if (PHP_SAPI !== 'cli') {
    exit("CLI only\n");
}
require __DIR__ . '/../app/bootstrap.php';

use Onswitchopensips\App;
use Onswitchopensips\Integrations\OpenSIPS\OpensipsProvisioner;
use Onswitchopensips\Repositories\CdrRepository;
use Onswitchopensips\Services\Billing\LedgerService;
use Onswitchopensips\Services\Billing\PrepaidService;
use Onswitchopensips\Services\Billing\RateResolver;
use Onswitchopensips\Services\Billing\RatingService;
use Onswitchopensips\Services\Cdr\CdrIngestService;
use Onswitchopensips\Services\Cdr\OpensipsAccImporter;
use Onswitchopensips\Services\Settings\SettingsService;

$loop = in_array('--loop', $argv, true);
$noImport = in_array('--no-import', $argv, true);
$importOnly = in_array('--import-only', $argv, true);
// Keep ingest ahead of live INVITE rate so every switch call lands in portal CDRs.
$limit = 800;
foreach ($argv as $a) {
    if (preg_match('/^--limit=(\d{1,5})$/', $a, $m)) {
        $limit = max(1, (int) $m[1]);
    }
}

$pdo = App::db();
$settings = new SettingsService($pdo);
$rating = new RatingService();
$ledger = new LedgerService($pdo);
$ingest = new CdrIngestService($pdo, $rating, new RateResolver($pdo, $settings), $ledger, new PrepaidService($pdo, $ledger, $rating), $settings, new CdrRepository($pdo));
$prepaid = new PrepaidService($pdo, $ledger, $rating);

// 1 = legacy one-commit-per-CDR; 256 default so live bursts commit in fewer transactions.
$commitBatch = (int) ($settings->get('cdr_ingest_commit_batch', '256') ?: 256);
$commitBatch = max(1, min(400, $commitBatch));
// Old installs stored 16 or 64. Treat those as unset so bulk ingest keeps up.
if ($commitBatch === 16 || $commitBatch === 64) {
    $commitBatch = 256;
}

$spool = App::basePath('storage/cdr_spool');
foreach ([$spool, "$spool/done", "$spool/failed"] as $d) {
    if (!is_dir($d)) {
        @mkdir($d, 0770, true);
    }
}

$opensips = null;
try {
    $opensips = OpensipsProvisioner::fromConfig();
} catch (\Throwable) {
    $opensips = null;
}
$accImporter = (!$noImport && $opensips !== null && $opensips->enabled())
    ? new OpensipsAccImporter($pdo, $opensips)
    : null;

/**
 * @param list<array{queue_id:?int,plan:array<string,mixed>}> $chunk
 */
$flushCommitChunk = static function (array $chunk) use ($ingest, $pdo): int {
    if ($chunk === []) {
        return 0;
    }
    $plans = [];
    foreach ($chunk as $item) {
        $plans[] = $item['plan'];
    }
    try {
        $ingest->commitPlans($plans);
        $ids = [];
        foreach ($chunk as $item) {
            if ($item['queue_id'] !== null) {
                $ids[] = (int) $item['queue_id'];
            }
        }
        if ($ids !== []) {
            $pdo->exec('DELETE FROM cdr_ingest_queue WHERE id IN (' . implode(',', $ids) . ')');
        }
        return count($chunk);
    } catch (\Throwable $e) {
        fwrite(STDERR, 'commit batch (' . count($chunk) . ') failed, falling back one-by-one: ' . $e->getMessage() . "\n");
        $done = 0;
        foreach ($chunk as $item) {
            try {
                // Same prepared plan (same maths); one-commit path. Idempotent keys prevent double charge.
                $ingest->commitPlans([$item['plan']]);
                if ($item['queue_id'] !== null) {
                    $pdo->prepare('DELETE FROM cdr_ingest_queue WHERE id = ?')->execute([(int) $item['queue_id']]);
                }
                $done++;
            } catch (\Throwable $e2) {
                $msg = $e2->getMessage();
                if ($item['queue_id'] !== null && (str_contains($msg, '1062') || str_contains($msg, 'Duplicate entry'))) {
                    $pdo->prepare('DELETE FROM cdr_ingest_queue WHERE id = ?')->execute([(int) $item['queue_id']]);
                    $done++;
                    continue;
                }
                if ($item['queue_id'] !== null) {
                    $pdo->prepare("UPDATE cdr_ingest_queue SET status = IF(attempts >= 4, 'failed', 'pending'), attempts = attempts + 1, last_error = ? WHERE id = ?")
                        ->execute([mb_substr($msg, 0, 480), $item['queue_id']]);
                }
                fwrite(STDERR, 'queue #' . ($item['queue_id'] ?? '?') . ' error: ' . $msg . "\n");
            }
        }
        return $done;
    }
};

$lastChallengeAt = 0;
$lastReclaimAt = 0;
$lastExpireAt = 0;
$lastPurgeAt = 0;
$processLimit = min(4000, max($limit, $limit * 5));
$importSlice = 1500;

$drainQueue = static function () use ($pdo, $ingest, $processLimit, $commitBatch, $flushCommitChunk, &$lastReclaimAt): int {
    $done = 0;
    $now = time();
    // Claim rows so a second drain worker cannot ingest the same queue id.
    if ($now - $lastReclaimAt >= 2) {
        $staleBefore = $now - 20;
        $pdo->exec(
            "UPDATE cdr_ingest_queue SET status = 'pending', last_error = NULL
             WHERE status = 'processing' AND (
                last_error IS NULL
                OR last_error NOT LIKE 'claim:%'
                OR CAST(SUBSTRING(last_error, 7) AS UNSIGNED) < " . (int) $staleBefore . '
             )'
        );
        $lastReclaimAt = $now;
    }
    $claimStamp = 'claim:' . time();
    $pdo->beginTransaction();
    try {
        $rows = $pdo->query("SELECT id, payload, source FROM cdr_ingest_queue WHERE status = 'pending' ORDER BY id LIMIT " . (int) $processLimit . " FOR UPDATE SKIP LOCKED")->fetchAll();
    } catch (\Throwable $e) {
        // Older MariaDB without SKIP LOCKED must still drain the queue immediately.
        fwrite(STDERR, 'queue claim SKIP LOCKED fallback: ' . $e->getMessage() . "\n");
        if ($pdo->inTransaction()) {
            $pdo->rollBack();
        }
        $pdo->beginTransaction();
        $rows = $pdo->query("SELECT id, payload, source FROM cdr_ingest_queue WHERE status = 'pending' ORDER BY id LIMIT " . (int) $processLimit . " FOR UPDATE")->fetchAll();
    }
    if ($rows !== []) {
        $ids = array_map(static fn ($r) => (int) $r['id'], $rows);
        $pdo->prepare('UPDATE cdr_ingest_queue SET status = \'processing\', last_error = ? WHERE id IN (' . implode(',', $ids) . ')')
            ->execute([$claimStamp]);
    }
    $pdo->commit();
    $prefetch = [];
    foreach ($rows as $row) {
        try {
            $payload = json_decode((string) $row['payload'], true, 16, JSON_THROW_ON_ERROR);
            $srcLabel = trim((string) ($row['source'] ?? 'worker'));
            if ($srcLabel === '') {
                $srcLabel = 'worker';
            }
            $prefetch[] = ['payload' => is_array($payload) ? $payload : [], 'source' => $srcLabel];
        } catch (\Throwable) {
            $prefetch[] = ['payload' => [], 'source' => 'worker'];
        }
    }
    $ingest->beginDrainPrefetch($prefetch);
    /** @var list<array{queue_id:?int,plan:array<string,mixed>}> $chunk */
    $chunk = [];
    $dupIds = [];
    try {
    foreach ($rows as $i => $row) {
        try {
            $payload = $prefetch[$i]['payload'] ?? [];
            $srcLabel = (string) ($prefetch[$i]['source'] ?? 'worker');
            $prepared = $ingest->prepareIngest(is_array($payload) ? $payload : [], $srcLabel);
            if (($prepared['status'] ?? '') === 'invalid') {
                throw new \RuntimeException(implode('; ', $prepared['errors'] ?? ['invalid']));
            }
            if (($prepared['status'] ?? '') === 'duplicate') {
                // Already ingested — drop queue row (never double charge).
                $dupIds[] = (int) $row['id'];
                $done++;
                continue;
            }
            if (($prepared['status'] ?? '') === 'replace' && isset($prepared['id'], $prepared['plan']) && is_array($prepared['plan'])) {
                $ingest->commitReplace((int) $prepared['id'], $prepared['plan']);
                $pdo->prepare('DELETE FROM cdr_ingest_queue WHERE id = ?')->execute([(int) $row['id']]);
                $done++;
                continue;
            }
            if (($prepared['status'] ?? '') !== 'ready' || !isset($prepared['plan']) || !is_array($prepared['plan'])) {
                throw new \RuntimeException('unexpected prepare status');
            }
            $chunk[] = ['queue_id' => (int) $row['id'], 'plan' => $prepared['plan']];
            if (count($chunk) >= $commitBatch) {
                $done += $flushCommitChunk($chunk);
                $chunk = [];
            }
        } catch (\Throwable $e) {
            $msg = $e->getMessage();
            if (str_contains($msg, '1062') || str_contains($msg, 'Duplicate entry')) {
                $pdo->prepare('DELETE FROM cdr_ingest_queue WHERE id = ?')->execute([(int) $row['id']]);
                $done++;
                continue;
            }
            $pdo->prepare("UPDATE cdr_ingest_queue SET status = IF(attempts >= 4, 'failed', 'pending'), attempts = attempts + 1, last_error = ? WHERE id = ?")
                ->execute([mb_substr($msg, 0, 480), $row['id']]);
            fwrite(STDERR, "queue #{$row['id']} error: {$msg}\n");
        }
    }
    if ($chunk !== []) {
        $done += $flushCommitChunk($chunk);
        $chunk = [];
    }
    if ($dupIds !== []) {
        $pdo->exec('DELETE FROM cdr_ingest_queue WHERE id IN (' . implode(',', $dupIds) . ')');
    }
    } finally {
        $ingest->endDrainPrefetch();
    }
    return $done;
};

$ingestPayloads = static function (array $items) use ($ingest, $commitBatch, $flushCommitChunk): int {
    $done = 0;
    if ($items === []) {
        return 0;
    }
    $ingest->beginDrainPrefetch($items);
    $chunk = [];
    try {
        foreach ($items as $item) {
            $payload = is_array($item['payload'] ?? null) ? $item['payload'] : [];
            $srcLabel = trim((string) ($item['source'] ?? 'worker'));
            if ($srcLabel === '') {
                $srcLabel = 'worker';
            }
            $prepared = $ingest->prepareIngest($payload, $srcLabel);
            if (($prepared['status'] ?? '') === 'invalid') {
                continue;
            }
            if (($prepared['status'] ?? '') === 'duplicate') {
                $done++;
                continue;
            }
            if (($prepared['status'] ?? '') === 'replace' && isset($prepared['id'], $prepared['plan']) && is_array($prepared['plan'])) {
                $ingest->commitReplace((int) $prepared['id'], $prepared['plan']);
                $done++;
                continue;
            }
            if (($prepared['status'] ?? '') !== 'ready' || !isset($prepared['plan']) || !is_array($prepared['plan'])) {
                continue;
            }
            $chunk[] = ['queue_id' => null, 'plan' => $prepared['plan']];
            if (count($chunk) >= $commitBatch) {
                $done += $flushCommitChunk($chunk);
                $chunk = [];
            }
        }
        if ($chunk !== []) {
            $done += $flushCommitChunk($chunk);
        }
    } finally {
        $ingest->endDrainPrefetch();
    }
    return $done;
};

$cycle = static function (int $cycleNum) use ($pdo, $prepaid, $limit, $spool, $accImporter, $commitBatch, $flushCommitChunk, $importOnly, $importSlice, $ingest, $drainQueue, $ingestPayloads, &$lastChallengeAt, &$lastExpireAt, &$lastPurgeAt): int {
    $done = 0;
    // Portal date-range delete writes this lock so ingest cannot recreate rows mid-purge.
    if (\Onswitchopensips\Services\Cdr\CdrSearchService::bulkDeletePaused()) {
        return 0;
    }
    $now = time();
    // Reservations expire rarely — not on every ACC poll.
    if ($now - $lastExpireAt >= 15) {
        $prepaid->expireStale();
        $lastExpireAt = $now;
    }

    $hasSpool = (glob($spool . '/*.json') ?: []) !== [];
    $hasQueue = false;
    try {
        $hasQueue = (bool) $pdo->query("SELECT 1 FROM cdr_ingest_queue WHERE status IN ('pending','processing') LIMIT 1")->fetchColumn();
    } catch (\Throwable) {
        $hasQueue = true;
    }
    $hasNewAcc = $accImporter !== null && $accImporter->hasNewAccountingRows();
    // Held 401s only need a slow scan when the switch is quiet.
    $needChallenge = $accImporter !== null && ($now - $lastChallengeAt >= 10);
    // Idle fast-path: nothing new in ACC, queue, or spool — wait for the next INSERT.
    if (!$hasSpool && !$hasQueue && !$hasNewAcc && !$needChallenge) {
        return 0;
    }

    // Import OpenSIPS accounting rows into the portal CDR queue when the opensips DB is configured.
    // Write CDRs after each small ACC slice so a burst does not wait for the whole pull.
    $pulledTotal = 0;
    if ($accImporter !== null && ($hasNewAcc || $needChallenge)) {
        try {
            if ($hasNewAcc) {
                $pulledCap = 0;
                while ($pulledCap < 20000) {
                    if ($importOnly) {
                        $pulled = $accImporter->import($importSlice);
                        $pulledTotal += $pulled;
                    } else {
                        $direct = $accImporter->pullDirect($importSlice);
                        $pulled = count($direct);
                        $pulledTotal += $pulled;
                        if ($direct !== []) {
                            $done += $ingestPayloads($direct);
                        }
                        $accImporter->ackDirect();
                    }
                    $pulledCap += $importSlice;
                    if ($pulled <= 0) {
                        break;
                    }
                }
            }
            if ($needChallenge) {
                $held = $accImporter->importHeldChallenges(min(400, max(80, $limit)));
                $pulledTotal += $held;
                $lastChallengeAt = $now;
                if ($held > 0 && !$importOnly) {
                    $done += $drainQueue();
                    $hasQueue = true;
                }
            }
            if ($pulledTotal > 0) {
                echo gmdate('c') . " queued {$pulledTotal} OpenSIPS acc row(s)\n";
                $hasQueue = true;
            }
        } catch (\Throwable $e) {
            fwrite(STDERR, 'opensips acc import: ' . $e->getMessage() . "\n");
        }
    }

    if ($importOnly) {
        return $pulledTotal;
    }

    if ($hasQueue || $hasSpool) {
        $done += $drainQueue();
    }

    // Legacy done/failed purge — rare; empty DELETE every tick still burns InnoDB.
    if ($now - $lastPurgeAt >= 30) {
        $lastPurgeAt = $now;
        try {
            $purged = $pdo->exec(
                "DELETE FROM cdr_ingest_queue WHERE status IN ('done','failed') ORDER BY id ASC LIMIT 2000"
            );
            if (is_int($purged) && $purged > 0) {
                echo gmdate('c') . " purged {$purged} old queue row(s)\n";
            }
        } catch (\Throwable $e) {
            fwrite(STDERR, 'queue purge: ' . $e->getMessage() . "\n");
        }
    }

    foreach (array_slice(glob($spool . '/*.json') ?: [], 0, $limit) as $file) {
        try {
            $data = json_decode((string) file_get_contents($file), true, 16, JSON_THROW_ON_ERROR);
            $list = is_array($data) && array_is_list($data) ? $data : [$data];
            $spoolChunk = [];
            foreach ($list as $item) {
                $prepared = $ingest->prepareIngest(is_array($item) ? $item : [], 'worker');
                if (($prepared['status'] ?? '') === 'invalid') {
                    throw new \RuntimeException(implode('; ', $prepared['errors'] ?? ['invalid']));
                }
                if (($prepared['status'] ?? '') === 'duplicate') {
                    $done++;
                    continue;
                }
                if (($prepared['status'] ?? '') === 'replace' && isset($prepared['id'], $prepared['plan']) && is_array($prepared['plan'])) {
                    $ingest->commitReplace((int) $prepared['id'], $prepared['plan']);
                    $done++;
                    continue;
                }
                if (($prepared['status'] ?? '') !== 'ready' || !isset($prepared['plan']) || !is_array($prepared['plan'])) {
                    throw new \RuntimeException('unexpected prepare status');
                }
                $spoolChunk[] = ['queue_id' => null, 'plan' => $prepared['plan']];
                if (count($spoolChunk) >= $commitBatch) {
                    $done += $flushCommitChunk($spoolChunk);
                    $spoolChunk = [];
                }
            }
            if ($spoolChunk !== []) {
                $done += $flushCommitChunk($spoolChunk);
            }
            rename($file, $spool . '/done/' . basename($file));
        } catch (\Throwable $e) {
            fwrite(STDERR, basename($file) . ' error: ' . $e->getMessage() . "\n");
            @rename($file, $spool . '/failed/' . basename($file));
        }
    }

    // Recordings are filesystem-discovered on the Recordings page / SIP media Record→Direct.
    // Worker must not scan CDRs or drain a recording link queue.

    return $done;
};

$cycleNum = 0;
$lastIdleLogAt = 0;
$idleStreak = 0;
do {
    $n = $cycle($cycleNum);
    $cycleNum++;
    if ($n > 0) {
        echo gmdate('c') . " processed {$n} CDR(s) (commit_batch={$commitBatch})\n";
        $idleStreak = 0;
    } else {
        $idleStreak++;
        if (time() - $lastIdleLogAt >= 30) {
            echo gmdate('c') . " processed 0 CDR(s) (commit_batch={$commitBatch})\n";
            $lastIdleLogAt = time();
        }
    }
    if ($loop) {
        // Quiet switch: check ACC about once a second. Live traffic stays on the 15ms catch-up poll.
        if ($n > 0) {
            continue;
        }
        usleep($idleStreak >= 2 ? 1_000_000 : 15_000);
    }
} while ($loop);
