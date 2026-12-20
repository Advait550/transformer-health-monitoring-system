/**
 * Health Score Calculation Module
 *
 * Strategy pattern: Frontend NEVER calculates the health score.
 * This module is the single source of truth for health score calculations.
 * Supports both standard multi-sensor scoring and Digital Twin hybrid scoring.
 */

const clamp = (val, min, max) => Math.min(Math.max(val, min), max);

/**
 * Calculates health score and status based on multi-sensor values
 * and optional Digital Twin thermal-physics outputs.
 *
 * @returns {object} { score, status, modelVersion }
 */
const calculate = (voltage, current, temperature, options = {}) => {
  const powerFactor = options.powerFactor !== undefined ? options.powerFactor : 0.95;
  const oilLevel = options.oilLevel !== undefined ? options.oilLevel : 85;
  const oilTemperature = options.oilTemperature !== undefined ? options.oilTemperature : 50;
  const vibrations = options.vibrations !== undefined ? options.vibrations : 1.2;
  const moisture = options.moisture !== undefined ? options.moisture : 15;
  const dga = options.dga !== undefined ? options.dga : 20;
  const digitalTwin = options.digitalTwin || null;

  const nominalVoltage = Number(process.env.NOMINAL_VOLTAGE) || 230;
  const voltageTolerance = Number(process.env.VOLTAGE_TOLERANCE) || 50;

  const nominalCurrent = Number(process.env.NOMINAL_CURRENT) || 50;
  const currentTolerance = Number(process.env.CURRENT_TOLERANCE) || 30;

  const nominalTemp = Number(process.env.NOMINAL_TEMP) || 50;
  const tempTolerance = Number(process.env.TEMP_TOLERANCE) || 40;

  // 1. Voltage is two-sided (both under-voltage and over-voltage are abnormal)
  const voltageDevPct = (Math.abs(voltage - nominalVoltage) / voltageTolerance) * 100;
  const voltageScore = 100 - clamp(voltageDevPct, 0, 100);

  // 2. Current & temperatures are one-sided (light load / cool oil are healthy)
  const currentOverPct = (Math.max(0, current - nominalCurrent) / currentTolerance) * 100;
  const currentScore = 100 - clamp(currentOverPct, 0, 100);

  const tempOverPct = (Math.max(0, temperature - nominalTemp) / tempTolerance) * 100;
  const tempScore = 100 - clamp(tempOverPct, 0, 100);

  // Extended parameter sub-scores
  const pfScore = clamp(powerFactor * 100, 0, 100);
  const oilLevelScore = clamp(oilLevel, 0, 100);

  const oilTempOverPct = (Math.max(0, oilTemperature - 55) / 35) * 100;
  const oilTempScore = 100 - clamp(oilTempOverPct, 0, 100);

  const vibrationScore = 100 - clamp((vibrations / 5.0) * 100, 0, 100);
  const moistureScore = 100 - clamp((moisture / 50.0) * 100, 0, 100);
  const dgaScore = 100 - clamp((dga / 100.0) * 100, 0, 100);

  // Weighted average across primary & extended sensors
  const sensorScore =
    voltageScore * 0.25 +
    currentScore * 0.20 +
    tempScore * 0.15 +
    pfScore * 0.10 +
    oilLevelScore * 0.10 +
    oilTempScore * 0.10 +
    vibrationScore * 0.04 +
    moistureScore * 0.03 +
    dgaScore * 0.03;

  let finalScore = sensorScore;
  let modelVersion = 'multi-sensor-v2';

  // 3. Digital Twin Hybrid Fusion: preserve physics-detected thermal anomalies & THI
  if (digitalTwin && Number.isFinite(Number(digitalTwin.twinHealthScore))) {
    const twinScore = clamp(Number(digitalTwin.twinHealthScore), 0, 100);
    finalScore = Math.min(sensorScore, twinScore);

    // Ensure an active ESP32/Twin thermal anomaly never displays as Healthy (>= 80)
    const absResidual = Math.abs(Number(digitalTwin.thermalResidual) || 0);
    if ((digitalTwin.twinStatus === 'THERMAL_ANOMALY' || absResidual >= 4.5) && finalScore >= 80) {
      finalScore = 74;
    }

    modelVersion = 'digital-twin-hybrid-v3';
  }

  const score = Math.round(finalScore);

  // Status rules per BRD v2.0:
  // < 60     -> Critical
  // 60 - <80 -> Warning
  // >= 80    -> Healthy
  let status = 'Healthy';
  if (score < 60) {
    status = 'Critical';
  } else if (score < 80) {
    status = 'Warning';
  }

  return {
    score,
    status,
    modelVersion,
  };
};

module.exports = {
  calculate,
};