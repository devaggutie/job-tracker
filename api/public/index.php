<?php

declare(strict_types=1);

use App\ApplicationHandler;
use App\AuthHandler;
use App\DashboardHandler;
use App\HealthHandler;
use App\Router;
use App\Session;

require __DIR__ . '/../vendor/autoload.php';

Session::start();

$router = new Router();
$router->get('/health', new HealthHandler());

$auth = new AuthHandler();
$router->get('/auth/csrf', [$auth, 'csrf']);
$router->post('/auth/register', [$auth, 'register']);
$router->post('/auth/login', [$auth, 'login']);
$router->post('/auth/logout', [$auth, 'logout']);
$router->get('/auth/me', [$auth, 'me']);

$apps = new ApplicationHandler();
$router->get('/applications', [$apps, 'index']);
$router->post('/applications', [$apps, 'create']);
$router->get('/applications/{id}', [$apps, 'show']);
$router->put('/applications/{id}', [$apps, 'update']);
$router->delete('/applications/{id}', [$apps, 'destroy']);

$dashboard = new DashboardHandler();
$router->get('/dashboard', [$dashboard, 'show']);

$method = $_SERVER['REQUEST_METHOD'] ?? 'GET';
$path = parse_url($_SERVER['REQUEST_URI'] ?? '/', PHP_URL_PATH) ?: '/';

if (str_starts_with($path, '/api/')) {
    $path = substr($path, 4);
} elseif ($path === '/api') {
    $path = '/';
}

try {
    $router->dispatch($method, $path);
} catch (Throwable $e) {
    error_log('unhandled error: ' . $e->getMessage());
    http_response_code(500);
    header('Content-Type: application/json');
    echo json_encode(['error' => 'internal server error']);
}
