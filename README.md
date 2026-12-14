# klanker-klipper-vision

## 1. Purpose

Provide a live camera feed and a health endpoint for a Klipper/Moonraker
printer, using an Android phone as the sensor. The phone stays folded and
locked; no screen interaction is required.

## 2. Scope

This is an overlay on an existing Klipper/Moonraker installation. It adds
camera ingestion, three output paths, and a watchdog set. It does not modify
`printer.cfg`, Klipper, Moonraker, or the print job path, and it holds no state
the printer needs. Removing the units and the nginx site returns the host to
its prior state.

## 3. Architecture

```
phone camera (scrcpy, H.264 in Matroska FIFO)
  |
  +-- ffmpeg tee
        +-- MPEG-TS  udp://127.0.0.1:5011  ->  go2rtc  ->  MSE / WebRTC / RTSP
        +-- HLS      $KV_DIR/hls           (2 s segments, 6 segment window)
        +-- MJPEG    $KV_DIR/snapshot.jpg  (1 frame / 5 s)
  |
  +-- state.json   online, captured_fps, device_state, frame_age, snapshot_age
```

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
- scrcpy extracted at `/opt/scrcpy/scrcpy`.
- go2rtc binary and config at `~/go2rtc/go2rtc` and `~/go2rtc/go2rtc.yaml`.
- Android phone with USB debugging enabled, USB passed through to the host.

The pipeline needs no GPU. All video paths are `-c:v copy`; the phone encodes.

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
| `KV_SOURCE` | `scrcpy` | `scrcpy` (camera) or `screenrecord` (display fallback) |
| `KV_CAMERA_ID` | `0` | Camera2 id; `0` is the logical rear camera |
| `KV_CAMERA_SIZE` | `1920x1080` | sensor capture |
| `KV_CAMERA_FPS` | `30` | sensor capture |
| `KV_SIZE` | `1280x720` | output scale |
| `KV_BITRATE` | `8000000` | phone-side encoder bitrate |
| `KV_SNAPSHOT_SECONDS` | `5` | JPEG cadence |
| `KV_STALL_SECONDS` | `15` | no-data threshold before restart |
| `KV_SERIAL` | unset | pin one device when several are attached |

`/state` keys: `online`, `captured_fps`, `device_state`
(`device`/`unauthorized`/`none`), `frame_age`, `snapshot_age`, `pipeline_pid`,
`uptime`, `updated`.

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

The cam page vendors go2rtc's `video-rtc.js` / `video-stream.js` and mounts a
`<video-stream>` element directly instead of nesting go2rtc's `stream.html`
iframe. The player is muted for autoplay, and a watchdog rebuilds it when the
peer fails or video progress stops. The HUD mode button cycles
`webrtc → webrtc/tcp → mse`; `webrtc/tcp` uses the TCP passive ICE candidate
when UDP is blocked. Diagnostic beacons are written to nginx's access log as
`/cam-diag?d=…` while debugging connection issues.

## 10. Troubleshooting

| Symptom | Check | Action |
|---|---|---|
| `/state` missing | `systemctl status klanker-klipper-vision` | read the unit log; a failed `adb` start is the usual cause |
| `device_state: none` | `adb devices` | replug the phone; confirm USB passthrough to the host |
| `device_state: unauthorized` | phone screen | accept the USB debugging prompt, then restart the unit |
| `online` false, frames stale | `journalctl -u klanker-klipper-vision` | scrcpy loses the camera if Samsung Camera opens; close it |
| Frame jumps or refocuses mid-print | camera id | pin a physical sensor: `KV_CAMERA_ID=3` (ultrawide, fixed focus) |
| Stream runs a minute behind, then freezes | go2rtc `bytes_recv` | producer stall; the go2rtc watchdog should restart it, otherwise `systemctl restart go2rtc` |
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
