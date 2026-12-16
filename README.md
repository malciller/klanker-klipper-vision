# klanker-klipper-vision

## 1. Purpose

Provide a live camera feed and a health endpoint for a Klipper/Moonraker
printer. The sensor is either a USB UVC webcam (permanent setup) or an
Android phone (Galaxy Z Fold 7, temporary/portable). The pipeline picks
whichever is available and switches between them live. With the phone, it
stays folded and locked; no screen interaction is required.

## 2. Scope

This is an overlay on an existing Klipper/Moonraker installation. It adds
camera ingestion, three output paths, and a watchdog set. It does not modify
`printer.cfg`, Klipper, Moonraker, or the print job path, and it holds no state
the printer needs. Removing the units and the nginx site returns the host to
its prior state.

## 3. Architecture

```
USB UVC webcam (v4l2)  OR  phone camera (scrcpy, H.264 in Matroska FIFO)
  |                                  |
  +--------------- ffmpeg tee <------+
        +-- MPEG-TS  udp://127.0.0.1:5011  ->  go2rtc  ->  MSE / WebRTC / RTSP
        +-- HLS      $KV_DIR/hls           (2 s segments, 6 segment window)
        +-- MJPEG    $KV_DIR/snapshot.jpg  (1 frame / 5 s)
  |
  +-- state.json   online, captured_fps, kind, source, device_state,
                   frame_age, snapshot_age
```

A webcam feeding native H.264 is stream-copied like the phone path. A webcam
that only offers MJPG/raw is transcoded to H.264 with x264 `ultrafast` at
`KV_USB_X264_SIZE` (default 1280x720) to protect small hosts.

nginx serves `$KV_DIR` on port 8080: `/state`, `/snapshot`, `/hls/`.

| Port | Service | Use |
|---|---|---|
| 8080 | nginx | state, snapshot, HLS playlist |
| 1984 | go2rtc | API and stream list |
| 8554 | go2rtc | RTSP |
| 8555 | go2rtc | WebRTC |
| 5011/udp | localhost only | pipeline to go2rtc |

## 4. Requirements

- Linux host with systemd and root access. A small LXC is sufficient.
- `adb`, `ffmpeg`, `python3`, `nginx`.
- scrcpy extracted at `/opt/scrcpy/scrcpy` (phone source only).
- go2rtc binary and config at `~/go2rtc/go2rtc` and `~/go2rtc/go2rtc.yaml`.
- Android phone with USB debugging enabled, USB passed through to the host
  (phone source only), **or** a USB UVC webcam passed through as in
  section 6.1.

The pipeline needs no GPU. Phone feeds are `-c:v copy` end to end (the phone
encodes); only MJPG-only webcams use the host CPU for an x264 ultrafast
transcode.

## 5. Installation

1. Install the packages.

   ```sh
   apt install -y ffmpeg adb nginx python3
   ```

2. Extract scrcpy to `/opt/scrcpy`. Release tarballs do not require FUSE.

3. Place go2rtc and its config. The unit reads the config from this fixed path,
   so `install.sh` does not copy it.

   ```sh
   mkdir -p ~/go2rtc
   cp go2rtc/go2rtc.yaml ~/go2rtc/go2rtc.yaml
   cp /path/to/go2rtc ~/go2rtc/go2rtc
   ```

4. Connect the phone and authorize it.

   ```sh
   adb devices        # state must read "device", not "unauthorized"
   ```

5. Install the services from the repo root.

   ```sh
   sudo ./install.sh
   ```

   `install.sh` renders the units and the nginx site from the invoking user,
   creates the `/usr/local` symlinks, enables the two timers, restarts the
   pipeline, and reloads nginx. Re-running it is safe and converges on one
   installed copy.

   To run the pipeline as root with a non-root home, as on the reference host:

   ```sh
   sudo KV_USER=root KV_HOME=/home/<user> ./install.sh
   ```

## 6. Configuration

Set these in the unit's `Environment=` lines, or override the whole set with
`KV_*` in a drop-in.

| Variable | Default | Meaning |
|---|---|---|
| `KV_DIR` | `~/klanker-klipper-vision` | runtime dir: state, snapshot, HLS, FIFO |
| `KV_SOURCE` | `auto` | `auto` (webcam first, else phone), `usb`, `scrcpy`, or `screenrecord` |
| `KV_USB_DEVICE` | unset | pin the v4l2 node (e.g. `/dev/video0`); unset = auto-detect |
| `KV_USB_FORMAT` | `auto` | `auto`, `h264`, `mjpeg`, or `raw`: forced v4l2 input format |
| `KV_USB_SIZE` | `1920x1080` | preferred capture size |
| `KV_USB_FPS` | `30` | capture framerate |
| `KV_USB_X264_SIZE` | `1280x720` | transcode cap for MJPG-only webcams |
| `KV_FLIP` | unset | mount orientation fix: `180` (inverted), `hflip`, or `vflip` |
| `KV_CAMERA_ID` | `0` | Camera2 id; `0` is the logical rear camera |
| `KV_CAMERA_SIZE` | `1920x1080` | sensor capture |
| `KV_CAMERA_FPS` | `30` | sensor capture |
| `KV_SIZE` | `1280x720` | output scale |
| `KV_BITRATE` | `8000000` | encoder bitrate (phone-side, or x264 when transcoding) |
| `KV_SNAPSHOT_SECONDS` | `5` | JPEG cadence |
| `KV_STALL_SECONDS` | `15` | no-data threshold before restart |
| `KV_SERIAL` | unset | pin one device when several are attached |

`/state` keys: `online`, `captured_fps`, `kind` (`usb`/`phone`), `source`
(human label), `device_state` (`device`/`unauthorized`/`none`), `frame_age`,
`snapshot_age`, `pipeline_pid`, `uptime`, `updated`.

### 6.1 USB webcam (permanent camera)

The pipeline auto-detects a USB UVC webcam: it scans
`/sys/class/video4linux/*` for devices attached over USB, creates the
`/dev/videoN` node (no udev runs in the container), and verifies it opens.
In `KV_SOURCE=auto` the webcam wins over the phone, and the choice is
re-checked every second while running — plugging the webcam in switches the
feed over, unplugging it falls back to the phone. No restart, no config edit.

The camera attaches to the **PVE host**, so the host must pass it into the
LXC once (this is the only host-side step; it needs a container reboot to
take effect):

1. Plug the webcam into the PVE host and note its id:

   ```sh
   lsusb                        # e.g. 0c45:6360 Microdia
   ls /dev/video*               # host kernel created /dev/video0 (uvcvideo)
   ```

2. Allow the video device and bind-mount it into the container
   (`/etc/pve/lxc/<vmid>.conf`, or `pct set`):

   ```ini
   lxc.cgroup2.devices.allow: c 81:* rwm
   lxc.mount.entry: /dev/video0 dev/video0 none bind,optional,create=file
   ```

   Adjust the bus number if the host enumerates the camera as `/dev/video1`
   or higher (then also allow/bind that node). USB storage-type webcams that
   present as `/dev/bus/usb` devices need the usual `c 189:* rwm` +
   `/dev/bus/usb` bind instead — `lsusb -t` shows which.

3. Reboot the container (`pct reboot <vmid>`) and verify from inside:

   ```sh
   ls -l /dev/video0
   ffmpeg -hide_banner -f v4l2 -list_formats all -i /dev/video0 | head
   ```

   `H264` in the compressed list means stream-copy; `MJPG`-only means the
   x264 transcode path (see `KV_USB_X264_SIZE`).

After that, `journalctl -u klanker-klipper-vision -f` should show
`camera source switch: scrcpy -> usb` and a `webcam plan:` line.

A webcam mounted inverted or mirrored — hanging from the top crossbar like
on the reference host — can be corrected with `KV_FLIP=180` (or `hflip` /
`vflip`). Set it in a drop-in (`/etc/systemd/system/
klanker-klipper-vision.service.d/flip.conf`) so re-running `install.sh`
does not wipe it. Flipping needs decoded frames, so a webcam that would
normally be stream-copied is transcoded instead. On the phone paths the
live tee stays a copy (no re-encode); there `KV_FLIP` only flips the
snapshot JPEGs.

## 7. Verification

```sh
systemctl is-active klanker-klipper-vision klanker-klipper-vision-watchdog.timer
curl -s http://127.0.0.1:8080/state | python3 -m json.tool
curl -sI http://127.0.0.1:8080/snapshot          # Content-Type: image/jpeg
curl -s http://127.0.0.1:1984/api/streams | python3 -m json.tool
```

Pass conditions: `online` is `true`, `captured_fps` is within one frame of
`KV_CAMERA_FPS`, `frame_age` is under 5 s, and go2rtc lists one producer on
stream `printer`.

## 8. Operation

```sh
sudo ./deploy.sh                              # after git pull: relink and restart
journalctl -u klanker-klipper-vision -f       # pipeline log
journalctl -u klanker-klipper-vision-watchdog # staleness checks
systemctl restart klanker-klipper-vision      # manual restart
```

The services execute the repo through symlinks, so a `git pull` plus
`deploy.sh` is the whole update. Keep the working tree owned by the deploy
user; root executes these files.

Two watchdogs run without operator input:

| Unit | Interval | Action |
|---|---|---|
| `klanker-klipper-vision-watchdog.timer` | 2 min | restarts the pipeline after 3 consecutive stale states |
| `go2rtc-watchdog.timer` | 30 s | restarts go2rtc when consumers are attached and `bytes_recv` stops advancing |

## 9. Client configuration

The cam page is `web/cam/index.html`. It has two layouts, selected by an
explicit parameter:

| URL | Use |
|---|---|
| `/cam/?ui=full` | standalone page with HUD and console |
| `/cam/?ui=mini` | Mainsail dashboard widget, video only |

`v=` is only a cache-buster. Default transport follows the layout: `full`
uses **WebRTC** (the shell iframe grants `autoplay; fullscreen`), `mini` uses
**MSE**. The HUD button or `?mode=webrtc|mse` overrides it, and the choice is
stored separately per layout (`cam-mode-full` / `cam-mode-mini`) so the mini
widget cannot force MSE onto the full page.

The player is created with `background=false` and is torn down/recreated when
the source goes down→up, when the tab is hidden→visible, and on `online` /
`pageshow`; this avoids reusing a half-open WebRTC peer after a camera or
network disconnect.

Mainsail, in `printer.cfg`-adjacent `moonraker.conf`:

```ini
[webcam printer]
service: iframe
stream_url: /cam/?ui=mini&v=5
```

The page must be served from the same origin as Mainsail. Do not derive the
layout from the viewport size: a phone showing the full page is small, and a
desktop widget can be wide.

The cam page embeds go2rtc's `stream.html` player in a non-interactive iframe
(`inert`, no pointer events, no native video controls) with `background=false`.
The full page defaults to WebRTC, while the dashboard widget defaults to
`mse`. The HUD mode button cycles `webrtc → mse`. The outer page destroys the
old iframe and creates a fresh element when the source drops, the tab is
hidden/shown, `pagehide`/`pageshow` restores it, or the browser comes back
online; a 2 s watchdog also rebuilds the player if its video stops advancing
or reports an error.

The page loads go2rtc through a same-origin `/go2rtc/` nginx proxy, not
directly on port 1984. go2rtc rejects cross-origin WebSocket connections, so
each nginx server that serves `/cam/` (the `:80`/`:81` Mainsail sites and the
`klanker-3d` site) needs:

```nginx
location /go2rtc/ {
    proxy_pass http://127.0.0.1:1984/;
    proxy_http_version 1.1;
    proxy_set_header Host $http_host;
    proxy_set_header Upgrade $http_upgrade;
    proxy_set_header Connection "upgrade";
    proxy_read_timeout 86400;
    proxy_send_timeout 86400;
    proxy_buffering off;
}
```

## 10. Troubleshooting

| Symptom | Check | Action |
|---|---|---|
| `/state` missing | `systemctl status klanker-klipper-vision` | read the unit log; a failed `adb` start is the usual cause |
| `device_state: none` | `adb devices` | replug the phone; confirm USB passthrough to the host |
| `device_state: unauthorized` | phone screen | accept the USB debugging prompt, then restart the unit |
| `online` false, frames stale | `journalctl -u klanker-klipper-vision` | scrcpy loses the camera if Samsung Camera opens; close it |
| Webcam not picked up | `ls /sys/class/video4linux` in the container | empty = host passthrough missing; redo section 6.1 step 2 |
| `mknod ... Operation not permitted` in the log | `lxc.cgroup2.devices.allow` | add `c 81:* rwm` on the host and reboot the container |
| Frame jumps or refocuses mid-print | camera id | pin a physical sensor: `KV_CAMERA_ID=3` (ultrawide, fixed focus) |
| Stream runs a minute behind, then freezes | go2rtc `bytes_recv` | producer stall; the go2rtc watchdog should restart it, otherwise `systemctl restart go2rtc` |
| Cam player shows "error", go2rtc logs `origin not allowed` | `/go2rtc/` nginx location on the view host | add the same-origin proxy shown in section 9; do not point the page at `:1984` directly |
| Cam page 404 | web server root | the page is served from the host web root, not from the container |

## 11. Files

| Path | Role |
|---|---|
| `src/klanker-klipper-vision-pipeline` | supervisor: device handling, source, ffmpeg tee, state, HLS/JPEG cadence |
| `src/klanker-klipper-vision-watchdog` | oneshot staleness check |
| `src/go2rtc-watchdog.sh` | oneshot producer-stall check |
| `systemd/*.in` | unit templates, rendered by `install.sh` |
| `nginx/klanker-klipper-vision` | port 8080 static API |
| `go2rtc/go2rtc.yaml` | reference stream definition |
| `web/cam/index.html` | cam page |
| `install.sh` | install and migrate |
| `deploy.sh` | relink and restart |

## 12. License

MIT. See [LICENSE](LICENSE).
