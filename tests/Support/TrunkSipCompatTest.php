<?php

declare(strict_types=1);

namespace Onswitchopensips\Tests\Support;

use Onswitchopensips\Integrations\OpenSIPS\OpensipsProvisioner;
use Onswitchopensips\Services\Sip\SipOptionsProbe;
use Onswitchopensips\Tests\TestCase;

final class TrunkSipCompatTest extends TestCase
{
    public function test_ip_trunk_attrs_carry_switch_contact_host(): void
    {
        $attrs = OpensipsProvisioner::trunkAttrs([
            'id' => 6,
            'auth_mode' => 'ip',
            'host' => '38.65.82.12',
            'from_user' => '',
            'from_domain' => '',
        ]);
        $this->assertTrue(str_contains($attrs, 'tid=6'));
        $host = OpensipsProvisioner::switchSipHost();
        if ($host !== '') {
            $this->assertTrue(str_contains($attrs, 'ch=' . rawurlencode($host)));
            $this->assertTrue(str_contains($attrs, 'fd=' . rawurlencode($host)));
        }
    }

    public function test_register_trunk_keeps_vendor_from_domain(): void
    {
        $attrs = OpensipsProvisioner::trunkAttrs([
            'id' => 9,
            'auth_mode' => 'register',
            'host' => 'sip.vendor.example',
            'auth_username' => 'acct100',
            'from_user' => '',
            'from_domain' => '',
        ]);
        $this->assertTrue(str_contains($attrs, 'fu=' . rawurlencode('acct100')));
        $this->assertTrue(str_contains($attrs, 'fd=' . rawurlencode('sip.vendor.example')));
    }

    public function test_ip_literal_resolves_to_itself(): void
    {
        $this->assertSame(['38.65.82.12'], SipOptionsProbe::resolvedIps('38.65.82.12'));
        $dial = SipOptionsProbe::outboundDialTarget('38.65.82.12', 5060);
        $this->assertSame('38.65.82.12', $dial['host']);
        $this->assertSame(5060, $dial['port']);
    }
}
