#!/bin/sh
# Install klanker-vision so the services run the code IN THIS REPO.
# Run from the repo root as root. The binaries in /usr/local are symlinks
# back here, so `git pull && systemctl restart klanker-vision` is the whole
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
KV_DIR=${KV_DIR:-$KV_HOME/klanker-vision}
GO2RTC=${GO2RTC:-$KV_HOME/go2rtc/go2rtc}

render() {
    sed -e "s|@KV_USER@|$KV_USER|g" \
        -e "s|@KV_HOME@|$KV_HOME|g" \
        -e "s|@KV_DIR@|$KV_DIR|g" \
        -e "s|@GO2RTC@|$GO2RTC|g" "$1" > "$2"
}

chmod 755 "$REPO"/src/klanker-vision-pipeline \
          "$REPO"/src/klanker-vision-watchdog \
          "$REPO"/src/go2rtc-watchdog.sh

ln -sfn "$REPO/src/klanker-vision-pipeline" /usr/local/bin/klanker-vision-pipeline
ln -sfn "$REPO/src/klanker-vision-watchdog" /usr/local/bin/klanker-vision-watchdog
ln -sfn "$REPO/src/go2rtc-watchdog.sh"      /usr/local/sbin/go2rtc-watchdog.sh

for tpl in systemd/*.service.in; do
    name=$(basename "$tpl" .in)
    render "$tpl" "/etc/systemd/system/$name"
    chmod 644 "/etc/systemd/system/$name"
done
for unit in systemd/*.timer; do
    install -m 644 "$unit" "/etc/systemd/system/$(basename "$unit")"
done

render nginx/klanker-vision /etc/nginx/sites-available/klanker-vision
chmod 644 /etc/nginx/sites-available/klanker-vision
ln -sf /etc/nginx/sites-available/klanker-vision /etc/nginx/sites-enabled/klanker-vision

mkdir -p "$KV_DIR/hls"

systemctl daemon-reload
systemctl enable --now klanker-vision.service
systemctl enable --now klanker-vision-watchdog.timer
systemctl enable --now go2rtc.service
systemctl enable --now go2rtc-watchdog.timer
systemctl restart klanker-vision.service
nginx -t && systemctl reload nginx

echo "installed from $REPO"
echo "  user=$KV_USER home=$KV_HOME dir=$KV_DIR go2rtc=$GO2RTC"
ls -l /usr/local/bin/klanker-vision-pipeline /usr/local/bin/klanker-vision-watchdog \
      /usr/local/sbin/go2rtc-watchdog.sh
