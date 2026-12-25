import json
import math
from collections import defaultdict, deque
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import joblib
import numpy as np
import pandas as pd
from sklearn.ensemble import HistGradientBoostingRegressor, RandomForestClassifier
from sklearn.metrics import f1_score, mean_absolute_error, mean_squared_error, r2_score

HOST = "127.0.0.1"
PORT = 8000

# Locked Simulink V3 Thermal Twin Parameters (125 kVA, 415 V, 50 Hz ONAN)
S_RATED = 125e3
P_CU_RATED = 2000.0
P_CORE_RATED = 350.0
R_OA = 0.00270
C_O = 2.43e5
R_WO = 0.0100
C_W = 2.40e4

OIL_LIMIT_C = 75.0
WDG_LIMIT_C = 95.0

MODEL_CACHE_PATH = Path(__file__).resolve().parent / "thms_ml_models.joblib"

# Rolling per-device history buffer (last 5 packets = 60 simulated min)
device_buffers = defaultdict(lambda: deque(maxlen=5))


def find_dataset_csv():
    here = Path(__file__).resolve().parent
    for base in (here, here.parent):
        matches = list(base.rglob("DT_V3_AI_Dataset.csv"))
        if matches:
            return matches[0]
    raise FileNotFoundError("DT_V3_AI_Dataset.csv not found in repository.")


def sim_two_node(r_oa, c_o, r_wo, c_w, kva, t_amb, t_init, dt_sec=900.0):
    m = len(kva)
    p_cu = P_CU_RATED * ((kva * 1000.0) / S_RATED) ** 2
    to = np.zeros(m, dtype=float)
    tw = np.zeros(m, dtype=float)
    to[0] = t_init
    tw[0] = t_init + 5.0

    inv_rwo = 1.0 / r_wo
    inv_roa = 1.0 / r_oa
    cw_h = c_w / dt_sec
    co_h = c_o / dt_sec

    a11 = cw_h + inv_rwo
    a12 = -inv_rwo
    a21 = -inv_rwo
    a22 = co_h + inv_rwo + inv_roa
    det_a = a11 * a22 - a12 * a21

    for k in range(1, m):
        b1 = cw_h * tw[k - 1] + p_cu[k]
        b2 = co_h * to[k - 1] + P_CORE_RATED + t_amb[k] * inv_roa
        tw[k] = (a22 * b1 - a12 * b2) / det_a
        to[k] = (a11 * b2 - a21 * b1) / det_a
    return to, tw


def build_fault_scenarios(df_slice, rng):
    kva = df_slice["KVA"].to_numpy(dtype=float)
    ati = df_slice["ATI"].to_numpy(dtype=float)
    oti = df_slice["OTI_meas"].to_numpy(dtype=float)
    m = len(df_slice)

    def pack(kva_s, oti_s, to_s, tw_s):
        d_oti = np.concatenate(([0.0], np.diff(oti_s)))
        loading_pct = (kva_s * 1000.0 / S_RATED) * 100.0
        res = oti_s - to_s
        wdg_oil_gap = tw_s - oti_s
        return np.column_stack(
            [kva_s, ati, oti_s, d_oti, loading_pct, to_s, tw_s, res, wdg_oil_gap]
        )

    # 1. Healthy (real field baseline)
    to_1, tw_1 = sim_two_node(R_OA, C_O, R_WO, C_W, kva, ati, oti[0])
    x1 = pack(kva, oti, to_1, tw_1)

    # 2. Overload (> 100% of 125 kVA rating; twin predicts the heating so residual stays small)
    kva_2 = np.maximum(kva * rng.uniform(1.45, 1.75, m), 126.0 + rng.uniform(0.0, 28.0, m))
    to_2, tw_2 = sim_two_node(R_OA, C_O, R_WO, C_W, kva_2, ati, oti[0])
    oti_2 = to_2 + rng.normal(0.0, 1.2, m)
    x2 = pack(kva_2, oti_2, to_2, tw_2)

    # 3. Cooling Degradation (normal load, degraded radiator R_oa * 3.0 -> both oil & winding heat up above healthy twin)
    to_3_act, tw_3_act = sim_two_node(R_OA * 3.0, C_O, R_WO, C_W, kva, ati, oti[0])
    oti_3 = to_3_act + rng.uniform(2.5, 6.0, m) + rng.normal(0.0, 1.0, m)
    tw_3 = np.maximum(tw_3_act + 6.0, oti_3 + rng.uniform(10.0, 18.0, m))
    x3 = pack(kva, oti_3, to_1, tw_3)

    # 4. Sensor Drift (normal load, +6 to +12 C OTI sensor bias with no physical winding rise)
    oti_4 = to_1 + rng.uniform(6.0, 12.0, m) + rng.normal(0.0, 0.5, m)
    x4 = pack(kva, oti_4, to_1, tw_1)

    x_all = np.vstack([x1, x2, x3, x4])
    y_all = np.array(
        ["Healthy"] * m
        + ["Overload"] * m
        + ["Cooling Degradation"] * m
        + ["Sensor Drift"] * m
    )
    return x_all, y_all


def train_or_load_models():
    if MODEL_CACHE_PATH.exists():
        bundle = joblib.load(MODEL_CACHE_PATH)
        print(f"[ML] Loaded cached models from {MODEL_CACHE_PATH.name}")
        print(f"[ML] Verified Test Metrics: {bundle['metrics']}")
        return bundle

    csv_path = find_dataset_csv()
    print(f"[ML] Training live models from {csv_path} ...")
    df = pd.read_csv(csv_path)
    df["Timestamp"] = pd.to_datetime(df["Timestamp"])
    df = df.sort_values("Timestamp").reset_index(drop=True)

    # Keep contiguous 15-min rows for leak-free temporal features
    ts_map = pd.Series(df.index.values, index=df["Timestamp"])

    def lookup_shift(minutes):
        target_ts = df["Timestamp"] + pd.Timedelta(minutes=minutes)
        return target_ts.map(ts_map)

    i15 = lookup_shift(-15)
    i30 = lookup_shift(-30)
    i45 = lookup_shift(-45)
    i60 = lookup_shift(-60)
    if60 = lookup_shift(60)

    valid = i15.notna() & i30.notna() & i45.notna() & i60.notna() & if60.notna()
    idx_cur = np.where(valid.values)[0]
    i15 = i15.values[valid].astype(int)
    i30 = i30.values[valid].astype(int)
    i45 = i45.values[valid].astype(int)
    i60 = i60.values[valid].astype(int)
    if60 = if60.values[valid].astype(int)

    kva = df["KVA"].values
    ati = df["ATI"].values
    oti = df["OTI_meas"].values
    t_oil_p = df["T_oil_pred"].values
    t_wdg = df["T_wdg_est"].values
    res_t = df["Residual_T"].values

    d_kva_15 = kva[idx_cur] - kva[i15]
    d_oti_15 = oti[idx_cur] - oti[i15]
    kva_1h = (kva[idx_cur] + kva[i15] + kva[i30] + kva[i45] + kva[i60]) / 5.0
    oti_1h = (oti[idx_cur] + oti[i15] + oti[i30] + oti[i45] + oti[i60]) / 5.0

    # Forecast target: 60-min temperature CHANGE (allows safe extrapolation during faults)
    x_fc = np.column_stack(
        [
            kva[idx_cur],
            ati[idx_cur],
            oti[idx_cur] - ati[idx_cur],
            t_oil_p[idx_cur] - ati[idx_cur],
            t_wdg[idx_cur] - oti[idx_cur],
            res_t[idx_cur],
            d_kva_15,
            d_oti_15,
            kva_1h,
            oti_1h - ati[idx_cur],
        ]
    )
    y_delta_60 = oti[if60] - oti[idx_cur]
    y_abs_60 = oti[if60]

    # Strict chronological 70% Train / 30% Test split
    sp = int(0.70 * len(x_fc))
    forecaster = HistGradientBoostingRegressor(
        max_iter=150, learning_rate=0.06, max_leaf_nodes=25, min_samples_leaf=20, random_state=42
    )
    forecaster.fit(x_fc[:sp], y_delta_60[:sp])

    pred_abs_te = oti[idx_cur[sp:]] + forecaster.predict(x_fc[sp:])
    fc_rmse = float(math.sqrt(mean_squared_error(y_abs_60[sp:], pred_abs_te)))
    fc_mae = float(mean_absolute_error(y_abs_60[sp:], pred_abs_te))
    fc_r2 = float(r2_score(y_abs_60[sp:], pred_abs_te))

    # 4-Class Fault Classifier (Random Forest on strict chronological 70/30 split)
    dt_min = df["Timestamp"].diff().dt.total_seconds().fillna(900) / 60.0
    df_cont = df[dt_min == 15.0].reset_index(drop=True)
    sp_c = int(0.70 * len(df_cont))

    rng = np.random.default_rng(42)
    x_tr_c, y_tr_c = build_fault_scenarios(df_cont.iloc[:sp_c], rng)
    x_te_c, y_te_c = build_fault_scenarios(df_cont.iloc[sp_c:], rng)

    classifier = RandomForestClassifier(
        n_estimators=80, max_depth=14, min_samples_leaf=5, n_jobs=-1, random_state=42
    )
    classifier.fit(x_tr_c, y_tr_c)
    y_pred_c = classifier.predict(x_te_c)
    fault_f1 = float(f1_score(y_te_c, y_pred_c, average="macro") * 100.0)
    fault_acc = float(np.mean(y_pred_c == y_te_c) * 100.0)

    metrics = {
        "forecastRmseC": round(fc_rmse, 2),
        "forecastMaeC": round(fc_mae, 2),
        "forecastR2": round(fc_r2, 3),
        "faultAccuracyPct": round(fault_acc, 2),
        "faultMacroF1Pct": round(fault_f1, 2),
    }

    bundle = {
        "forecaster": forecaster,
        "classifier": classifier,
        "classes": list(classifier.classes_),
        "metrics": metrics,
    }
    joblib.dump(bundle, MODEL_CACHE_PATH)
    print(f"[ML] Training complete & cached -> {MODEL_CACHE_PATH.name}")
    print(
        f"[ML] 60-Min Forecaster: RMSE={metrics['forecastRmseC']} C | "
        f"MAE={metrics['forecastMaeC']} C | R2={metrics['forecastR2']}"
    )
    print(
        f"[ML] 4-Class Random Forest: Accuracy={metrics['faultAccuracyPct']}% | "
        f"Macro F1={metrics['faultMacroF1Pct']}%"
    )
    return bundle


MODELS = train_or_load_models()


def predict_telemetry(payload):
    dev_id = str(payload.get("deviceId", "DT-01"))
    kva = float(payload["kva"])
    ati = float(payload["ati"])
    oti = float(payload["oti"])
    t_oil_pred = float(payload["t_oil_pred"])
    t_wdg_est = float(payload["t_wdg_est"])
    residual = float(payload.get("res", oti - t_oil_pred))

    buf = device_buffers[dev_id]
    prev = buf[-1] if len(buf) > 0 else None
    buf.append({"kva": kva, "oti": oti, "t_wdg": t_wdg_est})

    d_kva_15 = kva - prev["kva"] if prev else 0.0
    d_oti_15 = oti - prev["oti"] if prev else 0.0
    kva_1h = float(np.mean([p["kva"] for p in buf]))
    oti_1h = float(np.mean([p["oti"] for p in buf]))
    loading_pct = (kva * 1000.0 / S_RATED) * 100.0
    wdg_oil_gap = t_wdg_est - oti

    # 1. ML 4-Class Fault Classification (Random Forest)
    x_cls = np.array(
        [[kva, ati, oti, d_oti_15, loading_pct, t_oil_pred, t_wdg_est, residual, wdg_oil_gap]]
    )
    probs = MODELS["classifier"].predict_proba(x_cls)[0]
    classes = MODELS["classes"]
    prob_map = {cls: round(float(p) * 100.0, 1) for cls, p in zip(classes, probs)}
    best_idx = int(np.argmax(probs))
    fault_class = str(classes[best_idx])
    fault_confidence = round(float(probs[best_idx]) * 100.0, 1)

    # 2. ML 60-Min Oil & Winding Temperature Forecast
    x_fc = np.array(
        [
            [
                kva,
                ati,
                oti - ati,
                t_oil_pred - ati,
                wdg_oil_gap,
                residual,
                d_kva_15,
                d_oti_15,
                kva_1h,
                oti_1h - ati,
            ]
        ]
    )
    ml_delta_60 = float(MODELS["forecaster"].predict(x_fc)[0])

    # Preserve physical thermal trend if an injected fault is actively ramping up
    if fault_class in ("Overload", "Cooling Degradation") and d_oti_15 > 0.5:
        thermal_trend = min(d_oti_15 * 2.0, 14.0)
        forecast_oil_60 = oti + max(ml_delta_60, thermal_trend)
    else:
        forecast_oil_60 = oti + ml_delta_60

    forecast_oil_60 = round(float(np.clip(forecast_oil_60, ati, 130.0)), 2)

    # Project winding hot-spot 60 min ahead
    wdg_delta = forecast_oil_60 - oti
    if fault_class == "Overload" and len(buf) >= 2:
        wdg_step = max(0.0, buf[-1]["t_wdg"] - buf[-2]["t_wdg"])
        wdg_delta = max(wdg_delta, min(wdg_step * 1.8, 18.0))
    forecast_wdg_60 = round(float(np.clip(t_wdg_est + wdg_delta, forecast_oil_60, 155.0)), 2)

    # 3. Forward-Looking Time-to-Thermal-Limit (minutes)
    time_to_limit = None
    if oti >= OIL_LIMIT_C or t_wdg_est >= WDG_LIMIT_C:
        time_to_limit = 0
    elif len(buf) >= 2:
        steps = len(buf) - 1
        sim_minutes = 15.0 * steps
        oil_rate = (buf[-1]["oti"] - buf[0]["oti"]) / sim_minutes
        wdg_rate = (buf[-1]["t_wdg"] - buf[0]["t_wdg"]) / sim_minutes
        candidates = []
        if oil_rate > 0.03:
            candidates.append((OIL_LIMIT_C - oti) / oil_rate)
        if wdg_rate > 0.03:
            candidates.append((WDG_LIMIT_C - t_wdg_est) / wdg_rate)
        if candidates:
            min_t = min(candidates)
            if min_t <= 240.0:
                time_to_limit = int(round(max(1.0, min_t)))

    # 4. IEC 60076-7 Thermal Insulation Aging Acceleration Factor V = 2^((Tw - 98)/6)
    aging_rate = round(float(2.0 ** ((t_wdg_est - 98.0) / 6.0)), 3)

    # 5. Predictive 60-Min Risk Level & Maintenance Action
    if (
        forecast_wdg_60 >= WDG_LIMIT_C
        or forecast_oil_60 >= OIL_LIMIT_C
        or (fault_class in ("Overload", "Cooling Degradation") and fault_confidence >= 60.0)
    ):
        risk_60m = "Breach Imminent"
    elif (
        forecast_wdg_60 >= 80.0
        or forecast_oil_60 >= 62.0
        or (fault_class == "Sensor Drift" and fault_confidence >= 55.0)
    ):
        risk_60m = "Thermal Stress Approaching"
    else:
        risk_60m = "Low Risk"

    recommendations = {
        "Healthy": "Operating within calibrated thermal envelope. Next routine preventive inspection as scheduled.",
        "Overload": "Sustained load above 125 kVA rating. Shed non-critical feeders to limit winding hot-spot insulation wear.",
        "Cooling Degradation": "Abnormal heat retention under normal load. Inspect radiator fins, oil circulation, and cooling fans.",
        "Sensor Drift": "OTI offset detected without matching load/winding rise. Schedule temperature sensor calibration check.",
    }

    return {
        "faultClass": fault_class,
        "faultConfidence": fault_confidence,
        "faultProbabilities": {
            "Healthy": prob_map.get("Healthy", 0.0),
            "Overload": prob_map.get("Overload", 0.0),
            "CoolingDegradation": prob_map.get("Cooling Degradation", 0.0),
            "SensorDrift": prob_map.get("Sensor Drift", 0.0),
        },
        "forecastOil60m": forecast_oil_60,
        "forecastWinding60m": forecast_wdg_60,
        "predictedRisk60m": risk_60m,
        "timeToLimitMin": time_to_limit,
        "agingRateFactor": aging_rate,
        "recommendation": recommendations[fault_class],
        "modelVersion": "rf-4class-hgb-60m-v1",
        "modelMetrics": MODELS["metrics"],
    }


class PredictHandler(BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        return  # Keep terminal clean during 1 Hz streaming

    def _send_json(self, code, obj):
        body = json.dumps(obj).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/health":
            self._send_json(200, {"status": "online", "metrics": MODELS["metrics"]})
        else:
            self._send_json(404, {"error": "Not found"})

    def do_POST(self):
        if self.path != "/predict":
            self._send_json(404, {"error": "Not found"})
            return
        try:
            length = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(length)
            payload = json.loads(raw.decode("utf-8"))
            result = predict_telemetry(payload)
            self._send_json(200, result)
        except Exception as exc:
            self._send_json(400, {"error": str(exc)})


if __name__ == "__main__":
    server = ThreadingHTTPServer((HOST, PORT), PredictHandler)
    print(f"[ML] Predictive Maintenance API running on http://{HOST}:{PORT}/predict")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\n[ML] Server stopped.")