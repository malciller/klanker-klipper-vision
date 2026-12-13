#!/bin/sh
# Apply repo changes to the running services. Run as root after a git pull.
# The installed entrypoints are symlinks into this repo, so a restart is all
# that is needed; no files are copied.
set -eu
[ "$(id -u)" = 0 ] || { echo "deploy.sh must run as root" >&2; exit 1; }

REPO=$(cd "$(dirname "$0")" && pwd)
for pair in \
    "$REPO/src/klanker-klipper-vision-pipeline:/usr/local/bin/klanker-klipper-vision-pipeline" \
    "$REPO/src/klanker-klipper-vision-watchdog:/usr/local/bin/klanker-klipper-vision-watchdog" \
    "$REPO/src/go2rtc-watchdog.sh:/usr/local/sbin/go2rtc-watchdog.sh"
do
    src=${pair%:*}; dst=${pair#*:}
    chmod 755 "$src"
    [ -L "$dst" ] || { echo "$dst is not a symlink; run install.sh once" >&2; exit 1; }
    ln -sfn "$src" "$dst"
done

systemctl daemon-reload
systemctl restart klanker-klipper-vision.service
echo "relinked from $REPO and restarted klanker-klipper-vision"
systemctl --no-pager --lines=0 status klanker-klipper-vision.service | head -3
