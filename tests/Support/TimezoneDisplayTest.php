<?php

declare(strict_types=1);

namespace Onswitchopensips\Tests\Support;

use Onswitchopensips\Support\Timezone;
use Onswitchopensips\Tests\TestCase;

final class TimezoneDisplayTest extends TestCase
{
    public function test_utc_cdr_time_shows_in_karachi(): void
    {
        $this->assertSame(
            '2026-12-30 03:04:26',
            Timezone::format('2026-12-29 22:04:26', 'Asia/Karachi')
        );
    }

    public function test_user_karachi_zone_is_used(): void
    {
        $this->assertSame('Asia/Karachi', Timezone::fromUser(['timezone' => 'Asia/Karachi']));
    }

    public function test_karachi_clock_label(): void
    {
        $this->assertSame('Karachi (Pakistan)', Timezone::label('Asia/Karachi'));
    }
}
