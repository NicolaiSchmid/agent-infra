#!/usr/bin/env bash
# Stops $1 (a systemd unit) while t3code is stalled on I/O: avg60 of t3code's
# cgroup io.pressure >= 30% for one minute. Atlas has no QEMU iothreads, so
# heavy I/O on the new disk can stall t3code's disk too.
U=$1; F=/sys/fs/cgroup/system.slice/t3code.service/io.pressure; hits=0
sleep 5
while systemctl is-active -q "$U"; do
  v=$(awk '/^some/{split($3,a,"=");print int(a[2])}' $F 2>/dev/null || echo 0)
  if [ "${v:-0}" -ge 30 ]; then hits=$((hits+1)); else hits=0; fi
  if [ $hits -ge 4 ]; then
    echo "$(date -Is) watchdog: stopping $U, t3code io stall ${v}%" >> /root/migrate/watchdog.log
    systemctl stop "$U"
  fi
  sleep 15
done
