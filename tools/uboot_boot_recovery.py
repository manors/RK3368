#!/usr/bin/env python3
"""
Send reboot over TTL serial, interrupt U-Boot autoboot with Ctrl+C,
run `bootrk recovery`, and print all serial output live.
"""
import argparse
import sys
import time
import serial


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("--port", required=True, help="TTL serial device (e.g. /dev/ttyUSB0)")
    p.add_argument("--baud", type=int, default=115200)
    p.add_argument("--cmd", default="bootrk recovery")
    p.add_argument("--duration", type=int, default=35)
    p.add_argument("--log", default=None)
    args = p.parse_args()

    log_fp = open(args.log, "wb") if args.log else None
    ser = serial.Serial(args.port, args.baud, timeout=0.01)
    ser.reset_input_buffer()
    print(f"[host] Opened {args.port} @ {args.baud}", flush=True)

    # Trigger reboot directly over serial (Android shell has reboot; fallback sysrq if needed)
    print("[host] Sending reboot over serial...", flush=True)
    ser.write(b"\r\nreboot\r\n")

    buf = b""
    stage = "wait_reboot"
    last_spam = 0.0
    t0 = time.time()
    boot_t = None

    try:
        while True:
            now = time.time()
            if boot_t is not None and (now - boot_t) >= args.duration:
                print(f"\n[host] Captured {args.duration}s. Done.", flush=True)
                break
            if boot_t is None and (now - t0) >= 60:
                print("\n[host] Timeout waiting for U-Boot prompt.", flush=True)
                break

            if stage == "catch" and (now - last_spam) >= 0.015:
                ser.write(b"\x03")
                last_spam = now

            data = ser.read(4096)
            if data:
                sys.stdout.buffer.write(data)
                sys.stdout.buffer.flush()
                if log_fp:
                    log_fp.write(data)
                    log_fp.flush()
                buf = (buf + data)[-2048:]

                if stage == "wait_reboot" and (b"bl31" in buf or b"U-Boot 2014" in buf):
                    stage = "catch"
                    ser.write(b"\x03")
                    last_spam = now

                if stage == "catch":
                    tail = buf[-32:].rstrip()
                    if b"Starting kernel" in buf:
                        print("\n[host] >>> Missed U-Boot prompt (0s delay), kernel started.\n", flush=True)
                        boot_t = now
                        stage = "missed"
                    elif b"Hit any key" not in buf[-16:] and (
                        b"RK3368#" in tail
                        or b"rk3368#" in tail
                        or b"uboot#" in tail
                        or tail.endswith(b"=>")
                        or (b"Hit any key" in buf and tail.endswith(b"#"))
                    ):
                        print(f"\n[host] >>> Caught U-Boot prompt! Sending: {args.cmd}\n", flush=True)
                        ser.write(b"\r\n")
                        time.sleep(0.1)
                        ser.write((args.cmd + "\r\n").encode("ascii"))
                        stage = "booting"
                        boot_t = now
    finally:
        ser.close()
        if log_fp:
            log_fp.close()


if __name__ == "__main__":
    main()
