const mqtt = require('mqtt');
const Transformer = require('../../models/Transformer');
const { processSensorTelemetry } = require('../../controllers/sensorController');

const MQTT_BROKER_URL = process.env.MQTT_BROKER_URL || 'mqtt://broker.hivemq.com:1883';
const MQTT_TOPIC = process.env.MQTT_TOPIC || 'kit_dt_monitor/+/telemetry';
const NOMINAL_VOLTAGE = Number(process.env.MQTT_NOMINAL_VOLTAGE) || 415; // Volts (L-L)

// Cache resolved device tag (e.g., "DT-01") -> MongoDB ObjectId string
const deviceIdCache = new Map();

async function resolveTransformerId(deviceTag) {
  if (deviceIdCache.has(deviceTag)) {
    return deviceIdCache.get(deviceTag);
  }

  // 1. Explicit override via server/.env (e.g., MQTT_DEFAULT_TRANSFORMER_ID=<24-char ObjectId>)
  if (process.env.MQTT_DEFAULT_TRANSFORMER_ID) {
    deviceIdCache.set(deviceTag, process.env.MQTT_DEFAULT_TRANSFORMER_ID);
    return process.env.MQTT_DEFAULT_TRANSFORMER_ID;
  }

  // 2. Match active transformer whose name contains the device tag (e.g., "DT-01")
  let transformer = await Transformer.findOne({
    name: { $regex: deviceTag, $options: 'i' },
    active: true,
  });

  // 3. Fallback: bind to the first active transformer in the database
  if (!transformer) {
    transformer = await Transformer.findOne({ active: true }).sort({ createdAt: 1 });
  }

  if (!transformer) {
    throw new Error(`No active Transformer found in MongoDB to bind device "${deviceTag}"`);
  }

  const idStr = transformer._id.toString();
  deviceIdCache.set(deviceTag, idStr);
  console.log(`[MQTT] Mapped device "${deviceTag}" -> Transformer "${transformer.name}" (${idStr})`);
  return idStr;
}

function initMqttService() {
  const client = mqtt.connect(MQTT_BROKER_URL, {
    clientId: `DT_Backend_${Math.random().toString(16).slice(2, 10)}`,
    reconnectPeriod: 3000,
  });

  client.on('connect', () => {
    console.log(`[MQTT] Connected to ${MQTT_BROKER_URL}`);
    client.subscribe(MQTT_TOPIC, (err) => {
      if (err) {
        console.error('[MQTT] Subscribe failed:', err.message);
      } else {
        console.log(`[MQTT] Subscribed to topic: ${MQTT_TOPIC}`);
      }
    });
  });

  client.on('message', async (topic, messageBuffer) => {
    try {
      const data = JSON.parse(messageBuffer.toString());

      // Watchdog frames have no numerical telemetry—log cleanly instead of failing DB validation
      if (data.status === 'COMM_TIMEOUT_WATCHDOG') {
        console.warn(`[MQTT] Watchdog alert from ${data.id || topic}: UART stream timeout`);
        return;
      }

      if (data.kva === undefined || data.oti === undefined || data.t_wdg_est === undefined) {
        console.warn('[MQTT] Ignored incomplete telemetry packet:', data);
        return;
      }

      const transformerId = await resolveTransformerId(data.id || 'DT-01');
      const kva = Number(data.kva);
      const voltage = NOMINAL_VOLTAGE;
      const current = Number(((kva * 1000) / (Math.sqrt(3) * voltage)).toFixed(2));

      const result = await processSensorTelemetry({
        transformerId,
        voltage,
        current,
        temperature: Number(data.t_wdg_est),   // Winding hot-spot estimate (°C)
        oilTemperature: Number(data.oti),      // Measured top-oil temperature (°C)
        digitalTwin: {
          kva,
          ambientTemperature: Number(data.ati),
          predictedOilTemperature: Number(data.t_oil_twin),
          thermalResidual: Number(data.res),
          twinHealthScore: Number(data.thi),
          twinStatus: data.status,
        },
      });

      console.log(
        `[MQTT] Ingested ${data.id} | ${kva.toFixed(1)} kVA | OTI=${data.oti}°C | Twdg=${data.t_wdg_est}°C -> Score=${result.healthScore} (${result.status})`
      );
    } catch (err) {
      console.error('[MQTT] Packet processing error:', err.message);
    }
  });

  client.on('error', (err) => {
    console.error('[MQTT] Connection error:', err.message);
  });

  return client;
}

module.exports = { initMqttService };