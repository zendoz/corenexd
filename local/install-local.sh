#!/usr/bin/env bash
# รันด้วย: sudo bash ~/projects/corenexd/local/install-local.sh
set -euo pipefail
SRC=/home/tsatzone/projects/corenexd
UUID=GPU-b66f20c2-6cdd-9930-43c6-9706706be2e1
getent group corenexd >/dev/null || groupadd --system corenexd
install -m 755 -o root -g root "$SRC/corenexd-local" /usr/local/bin/corenexd
install -m 644 -o root -g root "$SRC/local/60-corenexd.rules" /etc/udev/rules.d/60-corenexd.rules
udevadm control --reload
udevadm trigger --subsystem-match=hidraw --action=change
install -m 644 -o root -g root "$SRC/local/corenexd.service" /etc/systemd/system/corenexd.service
install -m 644 -o root -g root "$SRC/local/corenexd.path" /etc/systemd/system/corenexd.path
T=$(mktemp)
echo "tsatzone ALL=(root) NOPASSWD: /usr/bin/nvidia-smi -i $UUID -pl 150" >"$T"
visudo -cf "$T" && install -m 440 -o root -g root "$T" /etc/sudoers.d/gpu-watchdog
rm -f "$T"
systemctl daemon-reload
systemctl enable --now corenexd.path
sleep 3
systemctl --no-pager --lines=5 status corenexd
