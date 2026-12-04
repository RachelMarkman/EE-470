<?php
header("Content-Type: application/json");

require_once __DIR__ . "/db.php";
require_once __DIR__ . "/../../gemini_config.php";

function unavailable() {
    echo json_encode([
        "analysis" => "AI analysis is currently unavailable. Please try again."
    ]);
    exit;
}

// Prevent excessive API requests
$lock = fopen(__DIR__ . "/../../gemini_cooldown.txt", "c+");

if (!$lock || !flock($lock, LOCK_EX)) {
    unavailable();
}

$lastRequest = (int)stream_get_contents($lock);

if (time() - $lastRequest < 5) {
    flock($lock, LOCK_UN);
    fclose($lock);

    echo json_encode([
        "analysis" => "Please wait a few seconds before analyzing again."
    ]);
    exit;
}

ftruncate($lock, 0);
rewind($lock);
fwrite($lock, (string)time());
fflush($lock);
flock($lock, LOCK_UN);
fclose($lock);

// Retrieve the last 20 valid feeding records
$result = $conn->query(
    "SELECT timestamp, duration_s, ATE_g
     FROM FeedingEvents
     WHERE code = 1
     AND duration_s > 0
     AND ATE_g > 0
     ORDER BY timestamp DESC, event_id DESC
     LIMIT 20"
);

$records = [];

while ($row = $result->fetch_assoc()) {
    $records[] = [
        "timestamp" => $row["timestamp"],
        "duration_s" => (int)$row["duration_s"],
        "ATE_g" => (float)$row["ATE_g"],
        "speed_g_s" => round(
            $row["ATE_g"] / $row["duration_s"], 3
        )
    ];
}

if (count($records) < 2) {
    echo json_encode([
        "analysis" => "Not enough feeding records for analysis."
    ]);
    exit;
}

// Calculate previous feeding averages
$latest = $records[0];
$previous = array_slice($records, 1);
$count = count($previous);

$averages = [
    "duration_s" => round(
        array_sum(array_column($previous, "duration_s")) / $count, 2
    ),
    "ATE_g" => round(
        array_sum(array_column($previous, "ATE_g")) / $count, 2
    ),
    "speed_g_s" => round(
        array_sum(array_column($previous, "speed_g_s")) / $count, 3
    )
];

// Gemini analysis prompt
$prompt = "Analyze the following pet feeding records.
The records are ordered from newest to oldest.
Compare the newest feeding event with the provided
averages of all previous records.

Compare:
1. Eating duration in seconds.
2. Food consumed in grams.
3. Eating speed in grams per second.
4. Any unusual changes or trends.

Include numerical comparisons.
Use the provided averages for accuracy.
State whether the latest event appears NORMAL
or UNUSUAL. Explain any significant differences.
Keep the response concise and easy to understand.
Use plain text without Markdown formatting.
Do not diagnose medical conditions.

Latest feeding event:
" . json_encode($latest) . "

Previous feeding averages:
" . json_encode($averages) . "

Feeding records:
" . json_encode($records);

$model = "gemini-3.5-flash-lite";

$url = "https://generativelanguage.googleapis.com/v1beta/models/"
     . $model . ":generateContent";

$payload = [
    "contents" => [
        [
            "parts" => [
                ["text" => $prompt]
            ]
        ]
    ],
    "generationConfig" => [
        "temperature" => 0.2,
        "maxOutputTokens" => 2048,
        "responseMimeType" => "text/plain"
    ]
];

$ch = curl_init($url);

curl_setopt_array($ch, [
    CURLOPT_POST => true,
    CURLOPT_RETURNTRANSFER => true,
    CURLOPT_TIMEOUT => 60,
    CURLOPT_HTTPHEADER => [
        "Content-Type: application/json",
        "x-goog-api-key: " . GEMINI_API_KEY
    ],
    CURLOPT_POSTFIELDS => json_encode($payload)
]);

$response = curl_exec($ch);
$status = curl_getinfo($ch, CURLINFO_HTTP_CODE);
$curlError = curl_errno($ch);

curl_close($ch);

if ($curlError !== 0 || $response === false || $status !== 200) {
    error_log("Gemini API error: HTTP " . $status .
              ", cURL " . $curlError);
    unavailable();
}

$data = json_decode($response, true);

$analysis = "";

foreach ($data["candidates"][0]["content"]["parts"] ?? [] as $part) {
    if (isset($part["text"]) && empty($part["thought"])) {
        $analysis .= $part["text"] . "\n";
    }
}

$analysis = trim($analysis);

if ($analysis === "") {
    unavailable();
}

echo json_encode(["analysis" => $analysis]);

$conn->close();
