#include <Arduino.h>
#include <Wire.h>
#include <HX711.h>
#include <Adafruit_GFX.h>
#include <Adafruit_SSD1306.h>
#include <ESP8266WiFi.h>
#include <ESP8266HTTPClient.h>
#include <WiFiClientSecureBearSSL.h>
#include <ArduinoJson.h>

// Wi-Fi and server settings
const char* WIFI_SSID = "RachelComputer";
const char* WIFI_PASSWORD = "";
const char* API_KEY = "";

const char* SERVER_URL =
    "https://rachelmarkman.com/petfeeder/receive.php";

// Pin assignments
#define HX_DT D5
#define HX_SCK D6
#define IR_PIN D7
#define BUTTON_PIN D0
#define LED_PIN D8

// Calibration and adjustable settings
float calibrationFactor = 264.10;
const float EMPTY_THRESHOLD = 10.0;
const float MIN_CONSUMPTION = 2.0;
const unsigned long INACTIVITY_MS = 3000;
const unsigned long DEBOUNCE_MS = 50;

HX711 scale;
Adafruit_SSD1306 display(128, 64, &Wire, -1);

bool oledReady = false;
bool scaleReady = false;
bool sessionActive = false;
bool bowlEmpty = false;

float currentWeight = 0;
float startWeight = 0;

unsigned long sessionStart = 0;
unsigned long lastPresence = 0;
unsigned long lastWiFiAttempt = 0;
unsigned long lastSendAttempt = 0;
unsigned long lastWeightRead = 0;

int lastButtonReading = HIGH;
int stableButton = HIGH;
unsigned long buttonChangeTime = 0;

String lastOperation = "READY";
float lastAmount = 0;

// Pending event queue
struct FeedingEvent {
    int duration;
    float amount;
    int code;
    String requestId;
};

const int QUEUE_SIZE = 30;
FeedingEvent events[QUEUE_SIZE];

int queueHead = 0;
int queueTail = 0;
int queueCount = 0;

unsigned long eventCounter = 0;
String bootId;

// Read scale weight
void read_weight() {
    if (scaleReady && scale.is_ready()) {
        float reading = scale.get_units(1);

        currentWeight =
            0.8 * currentWeight + 0.2 * reading;
    }
}

// Read IR sensor
bool read_presence() {
    return digitalRead(IR_PIN) == LOW;
}

// Update OLED
void update_oled() {
    if (!oledReady) return;

    display.clearDisplay();
    display.setTextColor(SSD1306_WHITE);
    display.setTextSize(2);
    display.setCursor(0, 0);

    if (bowlEmpty) {
        display.println("NO FOOD");
    } else {
        display.println(lastOperation);

        if (lastOperation == "ATE" ||
            lastOperation == "REFILL") {
            display.print(lastAmount, 1);
            display.println(" g");
        }
    }

    display.setTextSize(1);
    display.setCursor(0, 46);
    display.print("Food: ");
    display.print(max(0.0f, currentWeight), 1);
    display.println(" g");

    display.print(
        WiFi.status() == WL_CONNECTED
        ? "WiFi: Connected"
        : "WiFi: Offline"
    );

    display.display();
}

// Empty bowl warning
void check_warning() {
    if (currentWeight <= EMPTY_THRESHOLD) {
        bowlEmpty = true;
    } else if (currentWeight >= EMPTY_THRESHOLD + 2) {
        bowlEmpty = false;
    }

    digitalWrite(LED_PIN, bowlEmpty ? HIGH : LOW);
}

// Add event to transmission queue
bool queue_event(int duration, float amount, int code) {
    if (queueCount >= QUEUE_SIZE) {
        Serial.println("Event queue full!");
        return false;
    }

    FeedingEvent &event = events[queueTail];

    event.duration = duration;
    event.amount = amount;
    event.code = code;

    event.requestId =
        bootId + "-" + String(++eventCounter);

    queueTail = (queueTail + 1) % QUEUE_SIZE;
    queueCount++;

    Serial.print("Queued event: ");
    Serial.println(event.requestId);

    return true;
}

// Detect feeding sessions
void detect_session() {
    if (!scaleReady) return;

    bool presence = read_presence();
    unsigned long now = millis();

    if (presence) {
        if (!sessionActive) {
            sessionActive = true;
            sessionStart = now;
            startWeight = currentWeight;

            Serial.println("Feeding session started");
        }

        lastPresence = now;
    }

    if (sessionActive &&
        !presence &&
        now - lastPresence >= INACTIVITY_MS) {

        sessionActive = false;

        float consumed = startWeight - currentWeight;

        int duration = max(
            1UL,
            (lastPresence - sessionStart + 500) / 1000
        );

        if (consumed >= MIN_CONSUMPTION) {
            lastOperation = "ATE";
            lastAmount = consumed;

            queue_event(duration, consumed, 1);

            Serial.print("ATE: ");
            Serial.println(consumed);
        } else {
            Serial.println("NO EATING");
        }

        update_oled();
    }
}

// Handle refill button
void handle_refill() {
    int reading = digitalRead(BUTTON_PIN);
    unsigned long now = millis();

    if (reading != lastButtonReading) {
        buttonChangeTime = now;
        lastButtonReading = reading;
    }

    if (now - buttonChangeTime >= DEBOUNCE_MS &&
        reading != stableButton) {

        stableButton = reading;

        if (stableButton == LOW && scaleReady) {
            sessionActive = false;

            lastOperation = "REFILL";
            lastAmount = max(0.0f, currentWeight);

            queue_event(-1, lastAmount, -1);

            Serial.print("REFILL: ");
            Serial.println(lastAmount);

            update_oled();
        }
    }
}

// Reconnect Wi-Fi when necessary
void check_wifi() {
    if (WiFi.status() != WL_CONNECTED &&
        millis() - lastWiFiAttempt >= 10000) {

        lastWiFiAttempt = millis();

        WiFi.begin(WIFI_SSID, WIFI_PASSWORD);

        Serial.println("Reconnecting WiFi...");
    }
}

// Send queued event to PHP server
void send_record() {
    if (queueCount == 0 ||
        sessionActive ||
        WiFi.status() != WL_CONNECTED ||
        millis() - lastSendAttempt < 5000) {
        return;
    }

    lastSendAttempt = millis();

    FeedingEvent &event = events[queueHead];

    BearSSL::WiFiClientSecure client;

    // Certificate verification disabled for prototype
    client.setInsecure();

    HTTPClient http;

    if (!http.begin(client, SERVER_URL)) {
        return;
    }

    http.setTimeout(5000);

    http.addHeader(
        "Content-Type", "application/json"
    );

    http.addHeader("X-API-Key", API_KEY);
    http.addHeader("X-Request-ID", event.requestId);

    JsonDocument doc;

    doc["duration_s"] = event.duration;
    doc["ATE_g"] = event.amount;
    doc["code"] = event.code;

    String payload;
    serializeJson(doc, payload);

    int responseCode = http.POST(payload);
    String response = http.getString();

    Serial.print("HTTP response: ");
    Serial.println(responseCode);
    Serial.println(response);

    JsonDocument reply;

    if (responseCode == 200 &&
        !deserializeJson(reply, response)) {

        String status = reply["status"] | "";

        if (status == "success" ||
            status == "duplicate") {

            queueHead = (queueHead + 1) % QUEUE_SIZE;
            queueCount--;

            Serial.println("Event delivered");
        }
    }

    http.end();
}

void setup() {
    Serial.begin(115200);

    pinMode(IR_PIN, INPUT);
    pinMode(BUTTON_PIN, INPUT);
    pinMode(LED_PIN, OUTPUT);

    digitalWrite(LED_PIN, LOW);

    Wire.begin(D2, D1);

    oledReady = display.begin(
        SSD1306_SWITCHCAPVCC, 0x3C
    );

    scale.begin(HX_DT, HX_SCK);

    // Preserve calibration and empty-cup tare
    // after power interruption
    if (scale.wait_ready_timeout(3000)) {
        scale.set_scale(calibrationFactor);
        scale.set_offset(1076758);
        currentWeight = scale.get_units(10);
        scaleReady = true;
    } else {
        Serial.println("HX711 not detected");
    }

    bootId = String(ESP.getChipId(), HEX)
           + "-" + String(ESP.random(), HEX);

    WiFi.mode(WIFI_STA);
    WiFi.begin(WIFI_SSID, WIFI_PASSWORD);

    lastWiFiAttempt = millis();

    update_oled();

    Serial.println("Smart Pet Feeder started");
}

void loop() {
    read_weight();
    detect_session();
    handle_refill();

    if (scaleReady) {
        check_warning();
    }

    check_wifi();
    send_record();

    if (millis() - lastWeightRead >= 1000) {
        lastWeightRead = millis();

        Serial.print("Weight: ");
        Serial.print(currentWeight, 2);
        Serial.print(" g | IR: ");
        Serial.print(read_presence());
        Serial.print(" | Pending: ");
        Serial.println(queueCount);

        update_oled();
    }

    delay(20);
}
