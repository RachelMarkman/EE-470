<?php
header("Content-Type: application/json");

require_once __DIR__ . "/../../petfeeder_config.php";

$apiKey = $_SERVER["HTTP_X_API_KEY"] ?? "";

if (!hash_equals(PETFEEDER_API_KEY, $apiKey)) {
    http_response_code(401);
    echo json_encode(["error" => "Unauthorized"]);
    exit;
}

require_once __DIR__ . "/db.php";

$data = json_decode(file_get_contents("php://input"), true);

$requestId = $_SERVER["HTTP_X_REQUEST_ID"] ?? "";

if (!isset($data["duration_s"], $data["ATE_g"], $data["code"])) {
    http_response_code(400);
    echo json_encode(["error" => "Missing data"]);
    exit;
}

if (!preg_match('/^[a-zA-Z0-9_-]{1,64}$/', $requestId)) {
    http_response_code(400);
    echo json_encode(["error" => "Invalid request ID"]);
    exit;
}

$duration = filter_var($data["duration_s"], FILTER_VALIDATE_INT);
$ate = filter_var($data["ATE_g"], FILTER_VALIDATE_FLOAT);
$code = filter_var($data["code"], FILTER_VALIDATE_INT);

if ($duration === false || $ate === false ||
    $code === false || $ate < 0 ||
    !(($code == -1 && $duration == -1) ||
      ($code == 1 && $duration > 0 && $ate > 0))) {
    http_response_code(400);
    echo json_encode(["error" => "Invalid data"]);
    exit;
}

try {
    $stmt = $conn->prepare(
        "INSERT INTO FeedingEvents
         (duration_s, ATE_g, code, request_id)
         VALUES (?, ?, ?, ?)"
    );

    $stmt->bind_param("idis", $duration, $ate, $code, $requestId);
    $stmt->execute();

    echo json_encode(["status" => "success"]);

    $stmt->close();

} catch (mysqli_sql_exception $e) {
    if ($e->getCode() == 1062) {
        echo json_encode(["status" => "duplicate"]);
    } else {
        http_response_code(500);
        echo json_encode(["error" => "Database error"]);
    }
}

$conn->close();
