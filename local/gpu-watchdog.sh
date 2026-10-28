#!/usr/bin/env bash
# gpu-watchdog.sh — เฝ้า V100 SXM2 (ปั๊มต่อ 12V ตรง ไม่มี RPM ให้เช็ก) · รันเป็น user service
# อ่าน nvidia-smi ด้วย UUID (index เปลี่ยนได้ถ้าย้ายช่อง) · แจ้ง Telegram เฉพาะตอนสถานะเปลี่ยน
# ร้อนเกินขั้น crit → ลด power limit เหลือ 150W ผ่าน sudoers rule เฉพาะคำสั่งนี้ (ไม่คืนค่าเอง)
set -uo pipefail

UUID="${UUID:-GPU-b66f20c2-6cdd-9930-43c6-9706706be2e1}"   # Tesla V100-SXM2-16GB
WARN_GPU=78  WARN_MEM=80     # ต่ำกว่า Max Operating 83 / HBM 85
CRIT_GPU=84  CRIT_MEM=84     # ก่อน Slowdown 87 / HBM Max 85
SAFE_PL=150                  # Min Power Limit ของการ์ด
INTERVAL=10
TG="${TG:-$HOME/tools/tg_send.sh}"

state=ok
notify() { logger -t gpu-watchdog "$1"; "$TG" "🌡️ gpu-watchdog: $1"; }

while :; do
  out=$(timeout 5 /usr/bin/nvidia-smi -i "$UUID" \
        --query-gpu=temperature.gpu,temperature.memory,power.draw \
        --format=csv,noheader,nounits 2>&1)
  IFS=', ' read -r t m p <<<"$out"
  if ! [[ "$t" =~ ^[0-9]+$ && "$m" =~ ^[0-9]+$ ]]; then
    new=fail
  elif (( t >= CRIT_GPU || m >= CRIT_MEM )); then
    new=crit
  elif (( t >= WARN_GPU || m >= WARN_MEM )); then
    new=warn
  else
    new=ok
  fi

  if [[ "$new" != "$state" ]]; then
    case $new in
      fail) notify "❌ อ่าน SXM2 ไม่ได้ (การ์ดหลุด/ไดรเวอร์ค้าง?) — ${out:0:200}" ;;
      crit) sudo -n /usr/bin/nvidia-smi -i "$UUID" -pl "$SAFE_PL" >/dev/null 2>&1 \
              && act="ลด power limit → ${SAFE_PL}W แล้ว" || act="⚠️ ลด power limit ไม่สำเร็จ"
            notify "🔥 SXM2 GPU=${t}°C HBM=${m}°C ${p}W — ${act} · เช็กปั๊ม/น้ำ" ;;
      warn) notify "⚠️ SXM2 GPU=${t}°C HBM=${m}°C ${p}W" ;;
      ok)   notify "✅ SXM2 กลับปกติ GPU=${t}°C HBM=${m}°C (power limit ไม่คืนเอง: sudo nvidia-smi -i $UUID -pl 300)" ;;
    esac
    state=$new
  fi
  sleep "$INTERVAL"
done
