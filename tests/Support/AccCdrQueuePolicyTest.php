<?php

declare(strict_types=1);

namespace Onswitchopensips\Tests\Support;

use Onswitchopensips\Services\Cdr\OpensipsAccImporter;
use Onswitchopensips\Tests\TestCase;

final class AccCdrQueuePolicyTest extends TestCase
{
    public function test_skips_digest_challenge_when_final_response_exists(): void
    {
        $final = ['call-a' => true];
        $this->assertFalse(OpensipsAccImporter::shouldQueueAccountingRow('acc', 401, 'call-a', 30, $final));
        $this->assertTrue(OpensipsAccImporter::shouldQueueAccountingRow('acc', 403, 'call-a', 3, $final));
    }

    public function test_holds_bare_401_until_challenge_window(): void
    {
        $this->assertFalse(OpensipsAccImporter::shouldQueueAccountingRow('acc', 401, 'call-b', 5, []));
        $this->assertTrue(OpensipsAccImporter::shouldQueueAccountingRow(
            'acc',
            401,
            'call-b',
            OpensipsAccImporter::CHALLENGE_HOLD_SECONDS,
            []
        ));
    }

    public function test_skips_missed_calls_when_acc_already_has_callid(): void
    {
        $acc = ['call-c' => true];
        $this->assertFalse(OpensipsAccImporter::shouldQueueAccountingRow('missed_calls', 403, 'call-c', 10, ['call-c' => true], $acc));
        $this->assertTrue(OpensipsAccImporter::shouldQueueAccountingRow('missed_calls', 487, 'call-d', 10, ['call-d' => true], $acc));
    }
}
