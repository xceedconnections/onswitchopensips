<?php

declare(strict_types=1);

namespace Onswitchopensips;

use Onswitchopensips\Database\Connection;
use Onswitchopensips\Http\Request;
use Onswitchopensips\Middleware\AuthMiddleware;
use Onswitchopensips\Middleware\DesktopAuthMiddleware;
use Onswitchopensips\Services\Desktop\DesktopTokenService;
use Onswitchopensips\Middleware\CsrfMiddleware;
use Onswitchopensips\Middleware\FeatureVisibilityMiddleware;
use Onswitchopensips\Middleware\MiddlewareInterface;
use Onswitchopensips\Middleware\RoleMiddleware;
use Onswitchopensips\Middleware\TenantMiddleware;
use Onswitchopensips\Repositories\UserRepository;
use Onswitchopensips\Services\Access\FeatureVisibilityService;
use Onswitchopensips\Services\Auth\AuthService;
use Onswitchopensips\Services\Auth\SessionService;
use Onswitchopensips\Support\Env;

/** Tiny service registry (no DI container needed). */
final class App
{
    private static string $basePath = '';
    /** @var array<string,mixed> */
    private static array $config = [];
    private static ?\PDO $pdo = null;
    private static ?SessionService $session = null;
    private static ?Request $request = null;

    public static function boot(string $basePath): void
    {
        self::$basePath = rtrim($basePath, '\\/');
        // PHP-FPM sets ONSWITCHOPENSIPS_ENV_FILE; CLI cron must still find the installer env.
        $envFile = Env::get('ONSWITCHOPENSIPS_ENV_FILE');
        if (!is_string($envFile) || $envFile === '') {
            foreach ([
                '/etc/onswitchopensips/onswitchopensips.env',
                self::$basePath . '/config/.env',
                self::$basePath . '/.env',
            ] as $candidate) {
                if (is_readable($candidate)) {
                    $envFile = $candidate;
                    break;
                }
            }
        }
        if (is_string($envFile) && $envFile !== '') {
            Env::load($envFile);
        }
        foreach (['app', 'database', 'security'] as $name) {
            self::$config[$name] = require self::$basePath . "/config/{$name}.php";
        }
        date_default_timezone_set((string) self::config('app.timezone', 'UTC'));
        mb_internal_encoding('UTF-8');
    }

    public static function basePath(string $rel = ''): string
    {
        return self::$basePath . ($rel !== '' ? '/' . ltrim(str_replace('\\', '/', $rel), '/') : '');
    }

    public static function config(string $key, mixed $default = null): mixed
    {
        $cur = self::$config;
        foreach (explode('.', $key) as $part) {
            if (!is_array($cur) || !array_key_exists($part, $cur)) {
                return $default;
            }
            $cur = $cur[$part];
        }
        return $cur;
    }

    public static function setConfig(string $name, array $value): void
    {
        self::$config[$name] = $value;
    }

    public static function db(): \PDO
    {
        return self::$pdo ??= Connection::make((array) self::config('database.default'));
    }

    public static function setDb(?\PDO $pdo): void
    {
        self::$pdo = $pdo;
    }

    public static function session(): SessionService
    {
        return self::$session ??= new SessionService();
    }

    public static function setSession(?SessionService $s): void
    {
        self::$session = $s;
    }

    public static function request(): ?Request
    {
        return self::$request;
    }

    public static function setRequest(?Request $r): void
    {
        self::$request = $r;
    }

    public static function auth(): AuthService
    {
        return new AuthService(new UserRepository(self::db()), self::session(), self::db());
    }

    /** Resolve a middleware alias: auth | csrf | tenant | features | role:a,b */
    public static function middleware(string $spec): MiddlewareInterface
    {
        [$name, $arg] = array_pad(explode(':', $spec, 2), 2, '');
        return match ($name) {
            'auth'   => new AuthMiddleware(self::session(), new UserRepository(self::db())),
            'desktop_auth' => new DesktopAuthMiddleware(
                new DesktopTokenService(self::db()),
                new UserRepository(self::db())
            ),
            'csrf'   => new CsrfMiddleware(self::session()),
            'tenant' => new TenantMiddleware(),
            'features' => new FeatureVisibilityMiddleware(new FeatureVisibilityService(self::db())),
            'role'   => new RoleMiddleware(array_values(array_filter(explode(',', $arg)))),
            default  => throw new \InvalidArgumentException("Unknown middleware {$spec}"),
        };
    }
}
