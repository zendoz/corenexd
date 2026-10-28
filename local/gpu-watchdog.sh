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

COUNTER_EVERY=6              # ตัวนับสุขภาพ อ่านทุก 6 รอบ (= 60 วิ)
REPEAT_S=3600                # เตือนเรื่องเดิมซ้ำได้ไม่เกินชั่วโมงละครั้ง

state=ok
notify() { logger -t gpu-watchdog "$1"; "$TG" "🌡️ gpu-watchdog: $1"; }

# ตัวนับสะสมตั้งแต่บูต — เตือนเมื่อเพิ่มขึ้นจากรอบก่อน
# thermal/brake = µs ที่การ์ดลดความเร็วเอง · replay = PCIe ส่งซ้ำ (สัญญาณผ่าน adapter/สายเสีย)
# ecc_c/ecc_u = HBM error แก้ได้/แก้ไม่ได้ · retire = มีหน้าหน่วยความจำรอ retire
declare -A prev last_sent
loop=0
check_counters() {
  local q r
  q=$(timeout 5 /usr/bin/nvidia-smi -i "$UUID" \
      --query-gpu=clocks_event_reasons_counters.hw_thermal_slowdown,clocks_event_reasons_counters.hw_power_brake_slowdown,ecc.errors.corrected.volatile.total,ecc.errors.uncorrected.volatile.total,retired_pages.pending \
      --format=csv,noheader,nounits 2>/dev/null) || return
  r=$(timeout 5 /usr/bin/nvidia-smi -i "$UUID" -q 2>/dev/null | awk -F: '/Replays Since Reset/ {gsub(/ /,"",$2); print $2; exit}')
  local -A cur
  IFS=', ' read -r cur[thermal] cur[brake] cur[ecc_c] cur[ecc_u] cur[retire] <<<"$q"
  cur[replay]=$r
  local k d now msg
  now=$(date +%s)
  for k in thermal brake replay ecc_c ecc_u; do
    [[ "${cur[$k]}" =~ ^[0-9]+$ ]] || continue
    if [[ -n "${prev[$k]:-}" ]] && (( cur[$k] > prev[$k] )); then
      d=$(( cur[$k] - prev[$k] ))
      case $k in
        thermal) msg="🔥 SXM2 ลดความเร็วเพราะร้อน (HW Thermal Slowdown) +$((d / 1000)) ms" ;;
        brake)   msg="⚡ SXM2 โดน HW Power Brake +$((d / 1000)) ms — ไฟเข้า adapter ไม่พอ/ตก?" ;;
        replay)  msg="🔌 PCIe replay +$d (รวม ${cur[$k]}) — สัญญาณผ่าน adapter/สายมีปัญหา" ;;
        ecc_c)   msg="🧩 HBM ECC แก้ได้ +$d (รวม ${cur[$k]})" ;;
        ecc_u)   msg="❌ HBM ECC แก้ไม่ได้ +$d (รวม ${cur[$k]}) — งานบนการ์ดอาจผิด" ;;
      esac
      # ecc_u สำคัญ → แจ้งทุกครั้ง · ตัวอื่นไม่เกินชั่วโมงละครั้ง
      if [[ $k == ecc_u ]] || (( now - ${last_sent[$k]:-0} >= REPEAT_S )); then
        notify "$msg"; last_sent[$k]=$now
      fi
    fi
    prev[$k]=${cur[$k]}
  done
  if [[ "${cur[retire]}" == Yes && "${prev[retire]:-No}" != Yes ]]; then
    notify "🧩 SXM2 มีหน้าหน่วยความจำรอ retire — reboot/reset การ์ดเพื่อให้ retire"
  fi
  prev[retire]=${cur[retire]}
}

while :; do
  (( loop++ % COUNTER_EVERY == 0 )) && check_counters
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
