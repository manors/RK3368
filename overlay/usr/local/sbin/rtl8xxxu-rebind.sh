#!/bin/sh
for d in /sys/bus/usb/devices/*:*; do
    [ -e "$d/modalias" ] || continue
    grep -q "v0BDAp0179" "$d/modalias" || continue
    [ -e "$d/driver" ] || basename "$d" > /sys/bus/usb/drivers/rtl8xxxu/bind 2>/dev/null || true
done
