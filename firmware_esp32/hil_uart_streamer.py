import csv
import time
from pathlib import Path
import serial

COM_PORT = "COM3"          # <-- Change to your ESP32 COM port from Arduino IDE
BAUD_RATE = 115200
TX_ID = "DT-01"
STREAM_DELAY_SEC = 1.0     # 1 second real-time = 15 min simulated time

def find_csv():
    here = Path(__file__).resolve().parent
    for base in (here, here.parent):
        matches = list(base.rglob("DT_V3_AI_Dataset.csv"))
        if matches:
            return matches[0]
    raise FileNotFoundError("Could not find DT_V3_AI_Dataset.csv in firmware_esp32 or parent repo.")

def main():
    csv_path = find_csv()
    print(f"Using dataset: {csv_path}")
    print(f"Connecting to ESP32 on {COM_PORT} at {BAUD_RATE} baud...")
    ser = serial.Serial(COM_PORT, BAUD_RATE, timeout=2.0)
    time.sleep(2.0)  # Wait for ESP32 boot
    ser.reset_input_buffer()

    with open(csv_path, mode="r", newline="", encoding="utf-8") as f:
        reader = csv.DictReader(f)
        print("Streaming Digital Twin telemetry to ESP32 (Ctrl+C to stop)\n")

        for i, row in enumerate(reader, start=1):
            frame = (
                f"{TX_ID},{float(row['KVA']):.2f},{float(row['ATI']):.2f},"
                f"{float(row['OTI_meas']):.2f},{float(row['T_oil_pred']):.2f},"
                f"{float(row['T_wdg_est']):.2f},{float(row['Residual_T']):.2f},"
                f"{float(row['Health_Score']):.1f}\n"
            )
            ser.write(frame.encode("utf-8"))

            reply = ser.readline().decode("utf-8", errors="ignore").strip()
            print(f"[{i:04d} | {row['Timestamp']}] ESP32 -> {reply}")
            time.sleep(STREAM_DELAY_SEC)

if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        print("\nStopped by user.")