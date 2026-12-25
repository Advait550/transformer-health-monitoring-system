#include <Arduino.h>
#include <WiFi.h>
#include <PubSubClient.h>

// --- USER CONFIG (2.4 GHz Wi-Fi only) ---
const char* WIFI_SSID   = "Redmi Note 13 Pro 5G";
const char* WIFI_PASS   = "12341234";
const char* MQTT_BROKER = "broker.hivemq.com";
const int   MQTT_PORT   = 1883;
const char* MQTT_TOPIC  = "kit_dt_monitor/DT-01/telemetry";

#define STATUS_LED_PIN  2
#define UART_BAUD       115200
#define COMM_TIMEOUT_MS 3500

typedef struct {
  char  tx_id[12];
  float kva;
  float ati;
  float oti;
  float t_oil_pred;
  float t_wdg_est;
  float residual;
  float health_score;
} TelemetryPacket_t;

typedef struct {
  char payload[220];
} MqttMessage_t;

QueueHandle_t xTelemetryQueue;
QueueHandle_t xMqttQueue;

WiFiClient espClient;
PubSubClient mqttClient(espClient);
volatile bool mqttConnected = false;

// --- TASK 1 (Core 1, Priority 2): UART Acquisition ---
void Task_UART_Rx(void *pvParameters) {
  static char rxBuf[160];
  size_t idx = 0;

  for (;;) {
    while (Serial.available() > 0) {
      char c = Serial.read();
      if (c == '\n' || c == '\r') {
        if (idx > 0) {
          rxBuf[idx] = '\0';
          TelemetryPacket_t pkt;
          int parsed = sscanf(
            rxBuf, "%11[^,],%f,%f,%f,%f,%f,%f,%f",
            pkt.tx_id, &pkt.kva, &pkt.ati, &pkt.oti,
            &pkt.t_oil_pred, &pkt.t_wdg_est, &pkt.residual, &pkt.health_score
          );
          if (parsed == 8) {
            xQueueSend(xTelemetryQueue, &pkt, pdMS_TO_TICKS(50));
          }
          idx = 0;
        }
      } else if (idx < sizeof(rxBuf) - 1) {
        rxBuf[idx++] = c;
      }
    }
    vTaskDelay(pdMS_TO_TICKS(10));
  }
}

// --- TASK 2 (Core 0, Priority 1): Edge Processing & Watchdog ---
void Task_Edge_Monitor(void *pvParameters) {
  TelemetryPacket_t pkt;
  MqttMessage_t msg;

  for (;;) {
    if (xQueueReceive(xTelemetryQueue, &pkt, pdMS_TO_TICKS(COMM_TIMEOUT_MS)) == pdTRUE) {
      const char* status = "NORMAL";
      bool alert = false;

      if (fabs(pkt.residual) >= 4.5f) {
        status = "THERMAL_ANOMALY";
        alert = true;
      } else if (pkt.kva > 125.0f || pkt.t_wdg_est >= 98.0f) {
        status = "OVERLOAD";
        alert = true;
      } else if (pkt.kva >= 100.0f || pkt.health_score < 85.0f) {
        status = "WARNING";
        alert = true;
      }

      digitalWrite(STATUS_LED_PIN, alert ? HIGH : LOW);

      snprintf(
        msg.payload, sizeof(msg.payload),
        "{\"id\":\"%s\",\"kva\":%.2f,\"ati\":%.2f,\"oti\":%.2f,"
        "\"t_oil_twin\":%.2f,\"t_wdg_est\":%.2f,\"res\":%.2f,"
        "\"thi\":%.1f,\"status\":\"%s\",\"mqtt\":%d,\"core\":%d}",
        pkt.tx_id, pkt.kva, pkt.ati, pkt.oti,
        pkt.t_oil_pred, pkt.t_wdg_est, pkt.residual,
        pkt.health_score, status, mqttConnected ? 1 : 0, xPortGetCoreID()
      );

      Serial.println(msg.payload);
      xQueueOverwrite(xMqttQueue, &msg); // Always publish latest state without blocking
    } else {
      digitalWrite(STATUS_LED_PIN, !digitalRead(STATUS_LED_PIN));
      snprintf(
        msg.payload, sizeof(msg.payload),
        "{\"id\":\"DT-01\",\"status\":\"COMM_TIMEOUT_WATCHDOG\",\"mqtt\":%d}",
        mqttConnected ? 1 : 0
      );
      Serial.println(msg.payload);
      xQueueOverwrite(xMqttQueue, &msg);
    }
  }
}

// --- TASK 3 (Core 0, Priority 1): Wi-Fi & MQTT Telemetry Publisher ---
void Task_MQTT_Pub(void *pvParameters) {
  MqttMessage_t msg;
  mqttClient.setServer(MQTT_BROKER, MQTT_PORT);
  mqttClient.setBufferSize(512);

  WiFi.mode(WIFI_STA);
  WiFi.begin(WIFI_SSID, WIFI_PASS);

  for (;;) {
    if (WiFi.status() == WL_CONNECTED) {
      if (!mqttClient.connected()) {
        mqttConnected = false;
        String clientId = "ESP32_DT01_" + String((uint32_t)ESP.getEfuseMac(), HEX);
        if (mqttClient.connect(clientId.c_str())) {
          mqttConnected = true;
        }
      } else {
        mqttConnected = true;
        mqttClient.loop();
        if (xQueueReceive(xMqttQueue, &msg, pdMS_TO_TICKS(50)) == pdTRUE) {
          mqttClient.publish(MQTT_TOPIC, msg.payload);
        }
      }
    } else {
      mqttConnected = false;
    }
    vTaskDelay(pdMS_TO_TICKS(100));
  }
}

void setup() {
  Serial.begin(UART_BAUD);
  pinMode(STATUS_LED_PIN, OUTPUT);
  digitalWrite(STATUS_LED_PIN, LOW);

  xTelemetryQueue = xQueueCreate(10, sizeof(TelemetryPacket_t));
  xMqttQueue      = xQueueCreate(1, sizeof(MqttMessage_t)); // Length 1 for xQueueOverwrite

  xTaskCreatePinnedToCore(Task_UART_Rx,      "UART_Rx",      4096, NULL, 2, NULL, 1);
  xTaskCreatePinnedToCore(Task_Edge_Monitor, "Edge_Monitor", 4096, NULL, 1, NULL, 0);
  xTaskCreatePinnedToCore(Task_MQTT_Pub,     "MQTT_Pub",     6144, NULL, 1, NULL, 0);
}

void loop() {
  vTaskDelete(NULL);
}