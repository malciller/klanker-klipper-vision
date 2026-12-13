#!/bin/sh
# Install klanker-klipper-vision so the services run the code IN THIS REPO.
# Run from the repo root as root. The binaries in /usr/local are symlinks
# back here, so `git pull && systemctl restart klanker-klipper-vision` is the whole
# deploy loop -- no copies to drift.
set -eu

[ "$(id -u)" = 0 ] || { echo "install.sh must run as root" >&2; exit 1; }

REPO=$(cd "$(dirname "$0")" && pwd)

# The units and nginx site are templates: @KV_USER@, @KV_HOME@, @KV_DIR@,
# @GO2RTC@ are rendered here from the invoking user, so the repo carries no
# personal paths.
KV_USER=${KV_USER:-${SUDO_USER:-root}}
KV_HOME=${KV_HOME:-$(getent passwd "$KV_USER" | cut -d: -f6)}
[ -n "$KV_HOME" ] || { echo "cannot resolve home for $KV_USER" >&2; exit 1; }
KV_DIR=${KV_DIR:-$KV_HOME/klanker-klipper-vision}
GO2RTC=${GO2RTC:-$KV_HOME/go2rtc/go2rtc}

render() {
    sed -e "s|@KV_USER@|$KV_USER|g" \
        -e "s|@KV_HOME@|$KV_HOME|g" \
        -e "s|@KV_DIR@|$KV_DIR|g" \
        -e "s|@GO2RTC@|$GO2RTC|g" "$1" > "$2"
}

# --- delete the pre-rename install -------------------------------------
# This project used to be called klanker-vision. Every artefact carrying that
# name is removed, not disabled: one pipeline, one unit set, one nginx site,
# one runtime dir.
OLD=klanker-vision
for u in "$OLD.service" "$OLD-watchdog.timer" "$OLD-watchdog.service"; do
    systemctl disable --now "$u" >/dev/null 2>&1 || true
done
rm -f "/etc/systemd/system/$OLD.service" \
      "/etc/systemd/system/$OLD-watchdog.service" \
      "/etc/systemd/system/$OLD-watchdog.timer"
# hand-written drop-ins (the Discord OnFailure hook) are re-homed, not lost
if [ -d "/etc/systemd/system/$OLD.service.d" ]; then
    mkdir -p /etc/systemd/system/klanker-klipper-vision.service.d
    for d in "/etc/systemd/system/$OLD.service.d"/*.conf; do
        [ -e "$d" ] || continue
        sed "s/$OLD/klanker-klipper-vision/g" "$d" \
            > "/etc/systemd/system/klanker-klipper-vision.service.d/$(basename "$d")"
    done
    rm -rf "/etc/systemd/system/$OLD.service.d"
fi
rm -f "/usr/local/bin/$OLD-pipeline" "/usr/local/bin/$OLD-watchdog"
rm -f /usr/local/bin/__pycache__/"$OLD-"*.pyc
rm -f "/etc/nginx/sites-enabled/$OLD" "/etc/nginx/sites-available/$OLD"
# one runtime dir: move it rather than leave a second copy behind
if [ -d "$KV_HOME/$OLD" ] && [ ! -e "$KV_DIR" ]; then
    mv "$KV_HOME/$OLD" "$KV_DIR"
fi

chmod 755 "$REPO"/src/klanker-klipper-vision-pipeline \
          "$REPO"/src/klanker-klipper-vision-watchdog \
          "$REPO"/src/go2rtc-watchdog.sh

ln -sfn "$REPO/src/klanker-klipper-vision-pipeline" /usr/local/bin/klanker-klipper-vision-pipeline
ln -sfn "$REPO/src/klanker-klipper-vision-watchdog" /usr/local/bin/klanker-klipper-vision-watchdog
ln -sfn "$REPO/src/go2rtc-watchdog.sh"      /usr/local/sbin/go2rtc-watchdog.sh

for tpl in systemd/*.service.in; do
    name=$(basename "$tpl" .in)
    render "$tpl" "/etc/systemd/system/$name"
    chmod 644 "/etc/systemd/system/$name"
done
for unit in systemd/*.timer; do
    install -m 644 "$unit" "/etc/systemd/system/$(basename "$unit")"
done

render nginx/klanker-klipper-vision /etc/nginx/sites-available/klanker-klipper-vision
chmod 644 /etc/nginx/sites-available/klanker-klipper-vision
ln -sf /etc/nginx/sites-available/klanker-klipper-vision /etc/nginx/sites-enabled/klanker-klipper-vision

mkdir -p "$KV_DIR/hls"

systemctl daemon-reload
systemctl enable --now klanker-klipper-vision.service
systemctl enable --now klanker-klipper-vision-watchdog.timer
systemctl enable --now go2rtc.service
systemctl enable --now go2rtc-watchdog.timer
systemctl restart klanker-klipper-vision.service
nginx -t && systemctl reload nginx

echo "installed from $REPO"
echo "  user=$KV_USER home=$KV_HOME dir=$KV_DIR go2rtc=$GO2RTC"
ls -l /usr/local/bin/klanker-klipper-vision-pipeline /usr/local/bin/klanker-klipper-vision-watchdog \
      /usr/local/sbin/go2rtc-watchdog.sh
