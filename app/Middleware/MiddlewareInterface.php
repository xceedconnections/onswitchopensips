<?php

declare(strict_types=1);

namespace Onswitchopensips\Middleware;

use Onswitchopensips\Http\Request;
use Onswitchopensips\Http\Response;

interface MiddlewareInterface
{
    /** @param callable(Request):Response $next */
    public function handle(Request $request, callable $next): Response;
}
