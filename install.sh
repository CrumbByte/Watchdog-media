#!/usr/bin/env bash
set -Eeuo pipefail

ROOT=${ROOT:-/}
ENABLE=0
[[ ${1:-} == --enable ]] && ENABLE=1

install -D -m 0755 bin/cinema-display-watchdog \
  "$ROOT/usr/local/sbin/cinema-display-watchdog"
install -D -m 0644 systemd/cinema-display-watchdog.service \
  "$ROOT/etc/systemd/system/cinema-display-watchdog.service"

if [[ ! -e "$ROOT/etc/default/cinema-display-watchdog" ]]; then
  install -D -m 0644 config/cinema-display-watchdog.default \
    "$ROOT/etc/default/cinema-display-watchdog"
fi

echo "Installed cinema display watchdog files under $ROOT"

if (( ENABLE )); then
  [[ $ROOT == / ]] || {
    echo '--enable can only be used when ROOT=/' >&2
    exit 1
  }
  systemctl daemon-reload
  systemctl enable --now cinema-display-watchdog.service
  echo 'Enabled and started cinema-display-watchdog.service'
else
  echo 'The service was not enabled or started. Review the configuration first.'
fi
