<?php

declare(strict_types=1);

namespace Onswitchopensips\Support;

/**
 * Customer (user) account lifecycle: Active / Suspended / Closed.
 */
final class CustomerAccountStatus
{
    public const ACTIVE = 'active';
    public const SUSPENDED = 'suspended';
    public const CLOSED = 'closed';

    public static function normalize(?string $raw): string
    {
        $v = strtolower(trim((string) $raw));
        return match ($v) {
            self::SUSPENDED, 'inactive', 'paused' => self::SUSPENDED,
            self::CLOSED => self::CLOSED,
            default => self::ACTIVE,
        };
    }

    public static function label(?string $raw): string
    {
        return match (self::normalize($raw)) {
            self::SUSPENDED => 'Suspended',
            self::CLOSED => 'Closed',
            default => 'Active',
        };
    }

    /** @return array<string,string> */
    public static function options(): array
    {
        return [
            self::ACTIVE => 'Active',
            self::SUSPENDED => 'Suspended',
            self::CLOSED => 'Closed',
        ];
    }

    public static function allowsDialing(?string $raw): bool
    {
        return self::normalize($raw) === self::ACTIVE;
    }

    public static function recordsCdrOnBlock(?string $raw): bool
    {
        // If a packet still reaches OpenSIPS: Suspended → CDR disposition Suspended; Closed → no CDR.
        // Firewall policy denies Suspended/Closed peer IPs so those hits should not arrive.
        return self::normalize($raw) === self::SUSPENDED;
    }

    /** DialInvite / OpenSIPS DENY token. */
    public static function dialDeny(?string $raw): ?string
    {
        return match (self::normalize($raw)) {
            self::SUSPENDED => 'account_suspended',
            self::CLOSED => 'account_closed',
            default => null,
        };
    }
}
