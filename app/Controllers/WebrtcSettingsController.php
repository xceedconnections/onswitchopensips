<?php

declare(strict_types=1);

namespace Onswitchopensips\Controllers;

use Onswitchopensips\Http\Request;
use Onswitchopensips\Http\Response;
use Onswitchopensips\Services\System\WebrtcService;

final class WebrtcSettingsController extends BaseController
{
    public function index(Request $r, array $p = []): Response
    {
        return $this->view('settings/webrtc', [
            'title' => 'WebRTC',
            'status' => (new WebrtcService())->status(),
        ]);
    }

    public function enable(Request $r, array $p = []): Response
    {
        $res = (new WebrtcService())->enable();
        $this->audit($r, 'webrtc_enable', 'system', null, null, ['ok' => $res['ok']]);
        return $this->redirect($r, '/settings/webrtc', $res['detail'], $res['ok'] ? 'success' : 'danger');
    }

    public function disable(Request $r, array $p = []): Response
    {
        $res = (new WebrtcService())->disable();
        $this->audit($r, 'webrtc_disable', 'system', null, null, ['ok' => $res['ok']]);
        return $this->redirect($r, '/settings/webrtc', $res['detail'], $res['ok'] ? 'success' : 'danger');
    }
}
