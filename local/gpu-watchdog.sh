#!/usr/bin/env bash
# gpu-watchdog.sh — เฝ้า V100 ทั้ง 2 การ์ด · รันเป็น user service
# อ่าน nvidia-smi ด้วย UUID (index เปลี่ยนได้ถ้าย้ายช่อง) · แจ้ง Telegram เฉพาะตอนสถานะเปลี่ยน
# SXM2 (ปั๊มต่อ 12V ตรง ไม่มี RPM ให้เช็ก): ร้อนเกินขั้น crit → ลด power limit ผ่าน sudoers rule เฉพาะคำสั่งนี้ (ไม่คืนค่าเอง)
# PCIe: เตือนอย่างเดียว (burn test 2026-10-29 ที่ 250W: GPU 66°C · HBM 65°C นิ่ง · power limit 250W ตั้งโดย nvidia-v100-powerlimit)
set -uo pipefail

# ชื่อ|UUID|warn GPU|warn HBM|crit GPU|crit HBM|power limit ตอน crit (ว่าง = ไม่มี crit ไม่ตัด)
CARDS=(
  "SXM2|GPU-b66f20c2-6cdd-9930-43c6-9706706be2e1|78|80|84|84|150"   # Max Op 83 · Slowdown 87 · HBM Max 85 · min PL 150
  "PCIe|GPU-705d91a6-2e21-0701-0e73-e8ed735a3877|80|80|||"
)
INTERVAL=10
TG="${TG:-$HOME/tools/tg_send.sh}"
COUNTER_EVERY=6              # ตัวนับสุขภาพ อ่านทุก 6 รอบ (= 60 วิ)
REPEAT_S=3600                # เตือนเรื่องเดิมซ้ำได้ไม่เกินชั่วโมงละครั้ง

notify() { logger -t gpu-watchdog "$1"; "$TG" "🌡️ gpu-watchdog: $1"; }

# state/prev/last_sent ใช้ key "<ชื่อการ์ด>:<เรื่อง>"
declare -A state prev last_sent
loop=0

# ตัวนับสะสมตั้งแต่บูต — เตือนเมื่อเพิ่มขึ้นจากรอบก่อน
# thermal/brake = µs ที่การ์ดลดความเร็วเอง · replay = PCIe ส่งซ้ำ (สัญญาณผ่าน adapter/dock/สายเสีย)
# ecc_c/ecc_u = HBM error แก้ได้/แก้ไม่ได้ · retire = มีหน้าหน่วยความจำรอ retire
check_counters() {
  local name=$1 uuid=$2 q r
  q=$(timeout 5 /usr/bin/nvidia-smi -i "$uuid" \
      --query-gpu=clocks_event_reasons_counters.hw_thermal_slowdown,clocks_event_reasons_counters.hw_power_brake_slowdown,ecc.errors.corrected.volatile.total,ecc.errors.uncorrected.volatile.total,retired_pages.pending \
      --format=csv,noheader,nounits 2>/dev/null) || return
  r=$(timeout 5 /usr/bin/nvidia-smi -i "$uuid" -q 2>/dev/null | awk -F: '/Replays Since Reset/ {gsub(/ /,"",$2); print $2; exit}')
  local -A cur
  IFS=', ' read -r cur[thermal] cur[brake] cur[ecc_c] cur[ecc_u] cur[retire] <<<"$q"
  cur[replay]=$r
  local k pk d now msg
  now=$(date +%s)
  for k in thermal brake replay ecc_c ecc_u; do
    [[ "${cur[$k]}" =~ ^[0-9]+$ ]] || continue
    pk="$name:$k"
    if [[ -n "${prev[$pk]:-}" ]] && (( cur[$k] > prev[$pk] )); then
      d=$(( cur[$k] - prev[$pk] ))
      case $k in
        thermal) msg="🔥 $name ลดความเร็วเพราะร้อน (HW Thermal Slowdown) +$((d / 1000)) ms" ;;
        brake)   msg="⚡ $name โดน HW Power Brake +$((d / 1000)) ms — ไฟเข้าการ์ดไม่พอ/ตก?" ;;
        replay)  msg="🔌 $name: PCIe replay +$d (รวม ${cur[$k]}) — สัญญาณผ่าน adapter/dock/สายมีปัญหา" ;;
        ecc_c)   msg="🧩 $name HBM ECC แก้ได้ +$d (รวม ${cur[$k]})" ;;
        ecc_u)   msg="❌ $name HBM ECC แก้ไม่ได้ +$d (รวม ${cur[$k]}) — งานบนการ์ดอาจผิด" ;;
      esac
      # ecc_u สำคัญ → แจ้งทุกครั้ง · ตัวอื่นไม่เกินชั่วโมงละครั้ง
      if [[ $k == ecc_u ]] || (( now - ${last_sent[$pk]:-0} >= REPEAT_S )); then
        notify "$msg"; last_sent[$pk]=$now
      fi
    fi
    prev[$pk]=${cur[$k]}
  done
  if [[ "${cur[retire]}" == Yes && "${prev[$name:retire]:-No}" != Yes ]]; then
    notify "🧩 $name มีหน้าหน่วยความจำรอ retire — reboot/reset การ์ดเพื่อให้ retire"
  fi
  prev[$name:retire]=${cur[retire]}
}

check_temp() {
  local name=$1 uuid=$2 wg=$3 wm=$4 cg=$5 cm=$6 pl=$7 out t m p new act
  out=$(timeout 5 /usr/bin/nvidia-smi -i "$uuid" \
        --query-gpu=temperature.gpu,temperature.memory,power.draw \
        --format=csv,noheader,nounits 2>&1)
  IFS=', ' read -r t m p <<<"$out"
  if ! [[ "$t" =~ ^[0-9]+$ && "$m" =~ ^[0-9]+$ ]]; then
    new=fail
  elif [[ -n "$cg" ]] && (( t >= cg || m >= cm )); then
    new=crit
  elif (( t >= wg || m >= wm )); then
    new=warn
  else
    new=ok
  fi

  [[ "$new" == "${state[$name]:-ok}" ]] && return
  case $new in
    fail) notify "❌ อ่าน $name ไม่ได้ (การ์ดหลุด/ไดรเวอร์ค้าง?) — ${out:0:200}" ;;
    crit) sudo -n /usr/bin/nvidia-smi -i "$uuid" -pl "$pl" >/dev/null 2>&1 \
            && act="ลด power limit → ${pl}W แล้ว" || act="⚠️ ลด power limit ไม่สำเร็จ"
          notify "🔥 $name GPU=${t}°C HBM=${m}°C ${p}W — ${act} · เช็กปั๊ม/น้ำ" ;;
    warn) notify "⚠️ $name GPU=${t}°C HBM=${m}°C ${p}W" ;;
    ok)   if [[ -n "$pl" ]]; then
            notify "✅ $name กลับปกติ GPU=${t}°C HBM=${m}°C (power limit ไม่คืนเอง: sudo systemctl restart nvidia-v100-sxm2-powerlimit → 250W)"
          else
            notify "✅ $name กลับปกติ GPU=${t}°C HBM=${m}°C"
          fi ;;
  esac
  state[$name]=$new
}

while :; do
  for c in "${CARDS[@]}"; do
    IFS='|' read -r name uuid wg wm cg cm pl <<<"$c"
    (( loop % COUNTER_EVERY == 0 )) && check_counters "$name" "$uuid"
    check_temp "$name" "$uuid" "$wg" "$wm" "$cg" "$cm" "$pl"
  done
  (( loop++ ))
  sleep "$INTERVAL"
done
