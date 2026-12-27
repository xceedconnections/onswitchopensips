<?php

declare(strict_types=1);

namespace Onswitchopensips\Controllers;

use Onswitchopensips\Http\Request;
use Onswitchopensips\Http\Response;
use Onswitchopensips\Services\System\RestartService;

final class RestartController extends BaseController
{
    public function index(Request $r, array $p = []): Response
    {
        return Response::redirect(url('/settings/system-tools?tab=restart'));
    }

    public function opensips(Request $r, array $p = []): Response
    {
        $res = (new RestartService())->restartOpensips();
        try {
            $this->audit($r, 'restart_opensips', 'system', null, null, ['ok' => $res['ok']]);
        } catch (\Throwable) {
        }
        return $this->redirect($r, '/settings/system-tools?tab=restart', $res['detail'], $res['ok'] ? 'success' : 'danger');
    }

    public function server(Request $r, array $p = []): Response
    {
        $res = (new RestartService())->restartServer();
        try {
            $this->audit($r, 'restart_server', 'system', null, null, ['ok' => $res['ok']]);
        } catch (\Throwable) {
        }
        return $this->redirect($r, '/settings/system-tools?tab=restart', $res['detail'], $res['ok'] ? 'warning' : 'danger');
    }
}
