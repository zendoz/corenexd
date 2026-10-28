#!/usr/bin/env bash
# 2026-10-29 — corenexd เริ่มก่อน NVIDIA โหลด → DeviceAllow /dev/nvidia* ถูกทิ้ง → จอไม่แสดง temp
# รันด้วย: sudo bash ~/projects/corenexd/local/fix-boot-race.sh
# rollback: systemctl disable corenexd.path; rm /etc/systemd/system/corenexd.path;
#           ใส่ [Install] WantedBy=multi-user.target กลับใน corenexd.service; daemon-reload; enable corenexd
set -euo pipefail
SRC=/home/tsatzone/projects/corenexd/local
systemctl disable corenexd.service
install -m 644 -o root -g root "$SRC/corenexd.service" /etc/systemd/system/corenexd.service
install -m 644 -o root -g root "$SRC/corenexd.path" /etc/systemd/system/corenexd.path
systemctl daemon-reload
systemctl enable --now corenexd.path
systemctl restart corenexd.service
sleep 3
systemctl --no-pager --lines=3 status corenexd.path corenexd.service
