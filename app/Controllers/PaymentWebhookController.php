<?php

declare(strict_types=1);

namespace Onswitchopensips\Controllers;

use Onswitchopensips\Http\Request;
use Onswitchopensips\Http\Response;
use Onswitchopensips\Services\Payments\OnlinePaymentService;
use Onswitchopensips\Services\Payments\PaymentGatewayConfig;
use Onswitchopensips\Services\Payments\StripeClient;

/** Public Stripe webhook (no session / CSRF). Verifies Stripe-Signature. */
final class PaymentWebhookController extends BaseController
{
    public function stripe(Request $r, array $p = []): Response
    {
        $payload = (string) file_get_contents('php://input');
        $sig = (string) ($r->header('stripe-signature') ?? '');
        if ($payload === '' || $sig === '') {
            return Response::json(['ok' => false, 'error' => 'missing payload'], 400);
        }
        $cfg = new PaymentGatewayConfig($this->db());
        if ($cfg->stripeWebhookSecret() === '') {
            error_log('[onswitchopensips] stripe webhook: secret not configured');
            return Response::json(['ok' => false, 'error' => 'not configured'], 503);
        }
        try {
            $event = (new StripeClient($cfg))->constructEvent($payload, $sig);
        } catch (\Throwable $e) {
            error_log('[onswitchopensips] stripe webhook verify failed');
            return Response::json(['ok' => false, 'error' => 'invalid signature'], 400);
        }
        try {
            (new OnlinePaymentService($this->db()))->handleStripeEvent($event);
        } catch (\Throwable $e) {
            error_log('[onswitchopensips] stripe webhook handle: ' . $e->getMessage());
            return Response::json(['ok' => false, 'error' => 'handler error'], 500);
        }
        return Response::json(['ok' => true]);
    }
}
