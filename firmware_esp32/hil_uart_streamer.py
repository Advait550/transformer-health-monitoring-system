import csv
import time
from pathlib import Path
import serial

try:
    import msvcrt  # Built-in on Windows for non-blocking single-key input
except ImportError:
    msvcrt = None

COM_PORT = "COM3"          # Match your ESP32 COM port
BAUD_RATE = 115200
TX_ID = "DT-01"
STREAM_DELAY_SEC = 1.0     # 1 real second = 15 simulated minutes

MODES = {
    "0": "NORMAL",
    "1": "OVERLOAD",
    "2": "COOLING_DEGRADATION",
    "3": "SENSOR_DRIFT",
    "4": "COMM_TIMEOUT",
}


def find_csv():
    here = Path(__file__).resolve().parent
    for base in (here, here.parent):
        matches = list(base.rglob("DT_V3_AI_Dataset.csv"))
        if matches:
            return matches[0]
    raise FileNotFoundError(
        "Could not find DT_V3_AI_Dataset.csv in firmware_esp32 or parent repo."
    )


def print_banner():
    print("=" * 68)
    print("  DIGITAL TWIN HIL STREAMER — INTERACTIVE FAULT INJECTION MODE")
    print("=" * 68)
    print("  Press a key anytime (no Enter needed):")
    print("    [0] NORMAL               - Clean Digital Twin CSV replay")
    print("    [1] OVERLOAD             - 145+ kVA load & winding thermal ramp")
    print("    [2] COOLING DEGRADATION  - Normal load, rising OTI & twin residual")
    print("    [3] SENSOR DRIFT         - Flat +10 C OTI sensor bias")
    print("    [4] COMM TIMEOUT         - Pause UART to trigger ESP32 watchdog")
    print("    [q] QUIT                 - Stop cleanly")
    print("=" * 68 + "\n")


def poll_hotkey(current_mode, ramp):
    """Checks for a single keypress without blocking the 1-second stream."""
    if msvcrt is None:
        return current_mode, ramp, False

    quit_flag = False
    while msvcrt.kbhit():
        key = msvcrt.getch().decode("utf-8", errors="ignore").lower()
        if key == "q":
            quit_flag = True
        elif key in MODES and MODES[key] != current_mode:
            current_mode = MODES[key]
            ramp = 0.0
            print(f"\n>>> [MODE CHANGED] Active Scenario: {current_mode} <<<\n")
    return current_mode, ramp, quit_flag


def apply_fault(row, mode, ramp):
    """Applies physics-consistent perturbations to the Digital Twin telemetry."""
    kva = float(row["KVA"])
    ati = float(row["ATI"])
    oti = float(row["OTI_meas"])
    t_oil_pred = float(row["T_oil_pred"])
    t_wdg_est = float(row["T_wdg_est"])
    res = float(row["Residual_T"])
    thi = float(row["Health_Score"])

    if mode == "OVERLOAD":
        ramp = min(1.0, ramp + 0.20)  # Reaches full thermal stress over ~5 ticks
        kva = max(kva, 138.0 + 12.0 * ramp)  # 138 -> 150 kVA (> 125 kVA rated)
        heat_rise = 26.0 * ramp
        oti = oti + heat_rise
        # Twin predicts the heating from high load, so residual stays small
        t_oil_pred = t_oil_pred + heat_rise * 0.94
        t_wdg_est = max(t_wdg_est + 52.0 * ramp, oti + 22.0 + 12.0 * ramp)
        res = oti - t_oil_pred
        thi = max(22.0, thi - (18.0 + 52.0 * ramp))

    elif mode == "COOLING_DEGRADATION":
        ramp = min(1.0, ramp + 0.18)  # Radiator/fan failure causes heat retention
        kva = max(kva, 88.0)          # Normal/moderate load (NOT an overload)
        # Healthy twin still expects normal oil temp; real OTI drifts upward
        excess_heat = 3.0 + 12.0 * ramp
        oti = t_oil_pred + excess_heat
        t_wdg_est = max(t_wdg_est, oti + 14.0 + 6.0 * ramp)
        res = oti - t_oil_pred        # Crosses +4.5 C quickly -> THERMAL_ANOMALY
        thi = max(35.0, thi - (15.0 + 45.0 * ramp))

    elif mode == "SENSOR_DRIFT":
        # Flat +10 C OTI sensor bias independent of load or winding heating
        oti = t_oil_pred + 10.0
        res = oti - t_oil_pred        # Immediate +10 C residual -> THERMAL_ANOMALY
        thi = max(55.0, thi - 30.0)

    return kva, ati, oti, t_oil_pred, t_wdg_est, res, thi, ramp


def wait_with_hotkeys(duration, current_mode, ramp, ser=None, read_watchdog=False):
    """Sleeps in 50 ms slices so keyboard commands respond instantaneously."""
    end_time = time.monotonic() + duration
    while time.monotonic() < end_time:
        current_mode, ramp, quit_flag = poll_hotkey(current_mode, ramp)
        if quit_flag:
            return current_mode, ramp, True

        if read_watchdog and ser is not None and ser.in_waiting:
            reply = ser.readline().decode("utf-8", errors="ignore").strip()
            if reply:
                print(f"[WATCHDOG LISTEN] ESP32 -> {reply}")

        time.sleep(0.05)
    return current_mode, ramp, False


def main():
    csv_path = find_csv()
    print(f"Using dataset: {csv_path}")
    print(f"Connecting to ESP32 on {COM_PORT} at {BAUD_RATE} baud...")

    ser = serial.Serial(COM_PORT, BAUD_RATE, timeout=0.6)
    time.sleep(2.0)  # Allow ESP32 boot
    ser.reset_input_buffer()

    print_banner()

    mode = "NORMAL"
    ramp = 0.0
    step = 0

    try:
        while True:
            with open(csv_path, mode="r", newline="", encoding="utf-8") as f:
                reader = csv.DictReader(f)
                for row in reader:
                    mode, ramp, quit_flag = poll_hotkey(mode, ramp)
                    if quit_flag:
                        print("\nExiting cleanly...")
                        return

                    if mode == "COMM_TIMEOUT":
                        # Stay silent so ESP32 FreeRTOS 3.5s watchdog triggers
                        mode, ramp, quit_flag = wait_with_hotkeys(
                            0.5, mode, ramp, ser=ser, read_watchdog=True
                        )
                        if quit_flag:
                            print("\nExiting cleanly...")
                            return
                        continue

                    step += 1
                    kva, ati, oti, t_oil_pred, t_wdg_est, res, thi, ramp = apply_fault(
                        row, mode, ramp
                    )

                    frame = (
                        f"{TX_ID},{kva:.2f},{ati:.2f},{oti:.2f},"
                        f"{t_oil_pred:.2f},{t_wdg_est:.2f},{res:.2f},{thi:.1f}\n"
                    )
                    ser.write(frame.encode("utf-8"))

                    reply = ser.readline().decode("utf-8", errors="ignore").strip()
                    print(f"[{step:04d} | {mode:<19}] ESP32 -> {reply}")

                    mode, ramp, quit_flag = wait_with_hotkeys(
                        STREAM_DELAY_SEC, mode, ramp
                    )
                    if quit_flag:
                        print("\nExiting cleanly...")
                        return
    finally:
        ser.close()


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        print("\nStopped by user.")