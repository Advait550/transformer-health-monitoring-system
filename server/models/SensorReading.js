const mongoose = require('mongoose');

const sensorReadingSchema = new mongoose.Schema(
  {
    transformerId: {
      type: mongoose.Schema.Types.ObjectId,
      ref: 'Transformer',
      required: true,
      index: true,
    },
    voltage: {
      type: Number,
      required: [true, 'Voltage reading is required'],
    },
    current: {
      type: Number,
      required: [true, 'Current reading is required'],
    },
    temperature: {
      type: Number,
      required: [true, 'Temperature reading is required'],
    },
    powerFactor: {
      type: Number,
      default: 0.95,
    },
    oilLevel: {
      type: Number,
      default: 85, // %
    },
    oilTemperature: {
      type: Number,
      default: 50, // °C
    },
    vibrations: {
      type: Number,
      default: 1.2, // mm/s
    },
    moisture: {
      type: Number,
      default: 15, // ppm
    },
    dga: {
      type: Number,
      default: 20, // Dissolved Gas Analysis in ppm
    },
    digitalTwin: {
      kva: { type: Number },
      ambientTemperature: { type: Number },
      predictedOilTemperature: { type: Number },
      thermalResidual: { type: Number },
      twinHealthScore: { type: Number },
      twinStatus: { type: String },
    },
    mlPrediction: {
      faultClass: { type: String },
      faultConfidence: { type: Number },
      faultProbabilities: {
        Healthy: { type: Number },
        Overload: { type: Number },
        CoolingDegradation: { type: Number },
        SensorDrift: { type: Number },
      },
      forecastOil60m: { type: Number },
      forecastWinding60m: { type: Number },
      predictedRisk60m: { type: String },
      timeToLimitMin: { type: Number, default: null },
      agingRateFactor: { type: Number },
      recommendation: { type: String },
      modelVersion: { type: String },
    },
    timestamp: {
      type: Date,
      default: Date.now,
      index: true,
    },
  },
  {
    timestamps: true,
  }
);

sensorReadingSchema.index({ transformerId: 1, timestamp: -1 });

module.exports = mongoose.model('SensorReading', sensorReadingSchema);
