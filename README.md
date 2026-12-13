# klanker-vision

Camera pipeline and watchdogs for a Klipper/Moonraker 3D printer on a small
LXC. It turns an Android phone into the
printer camera without any screen interaction: scrcpy runs in headless camera
mode, ffmpeg re-muxes the H.264 into three outputs, and everything else watches
those outputs for staleness.

```
scrcpy --video-source=camera (H.264 / Matroska FIFO)
  └─ ffmpeg tee
       ├─ MPEG-TS → udp://127.0.0.1:5011   (go2rtc → MSE / WebRTC / RTSP)
       ├─ HLS      → $KV_DIR/hls           (2 s segments, 6-segment window)
       └─ MJPEG    → $KV_DIR/snapshot.jpg  (1 frame / 5 s)
  state.json: online, captured_fps, device_state, frame_age, snapshot_age …
```

nginx (`nginx/klanker-vision`) listens on **:8080** and serves the same
directory statically: `/state` → `state.json`, `/snapshot` → `snapshot.jpg`,
`/hls/` → the HLS playlist. The cam tab embeds
go2rtc's player (MSE) and health-checks `/cam-state`.

## Components

| file | role |
|---|---|
| `src/klanker-vision-pipeline` | supervisor: adb/device handling, scrcpy or screenrecord source, ffmpeg tee, state publishing, HLS/JPEG cadence |
| `src/klanker-vision-watchdog` | oneshot check called by a 2-minute timer; restarts the pipeline after 3 consecutive stale states |
| `src/go2rtc-watchdog.sh` | oneshot check called every 30 s; restarts go2rtc when consumers are attached but the producer byte counter stops advancing |
| `systemd/klanker-vision.service.in` | the pipeline unit (root, `KV_*` environment) |
| `systemd/klanker-vision-watchdog.{service,timer}` | staleness watchdog |
| `systemd/go2rtc.service.in` | go2rtc on :1984 (API), :8554 (RTSP), :8555 (WebRTC) |
| `systemd/go2rtc-watchdog.{service,timer}` | producer-stall watchdog |
| `go2rtc/go2rtc.yaml` | stream `printer` = `exec:ffmpeg -i udp://127.0.0.1:5011 -c copy -f rtsp {output}` |
| `web/cam/index.html` | standalone cam page: go2rtc MSE player + state/health wrapper |
| `nginx/klanker-vision` | :8080 static API for `/state`, `/snapshot`, `/hls/` |

## Environment (pipeline unit)

| var | default | meaning |
|---|---|---|
| `KV_DIR` | `~/klanker-vision` | runtime dir: `state.json`, `snapshot.jpg`, `hls/`, `live.mkv` |
| `KV_SOURCE` | `scrcpy` | `scrcpy` (camera) or `screenrecord` (display mirror fallback) |
| `KV_CAMERA_ID` | `0` | Camera2 id; `0` is the **logical** rear camera |
| `KV_CAMERA_SIZE` / `KV_CAMERA_FPS` | `1920x1080` / `30` | sensor capture |
| `KV_SIZE` | `1280x720` | output scale for UDP/HLS |
| `KV_BITRATE` | `8000000` | H.264 bitrate (phone-side encoder) |
| `KV_SNAPSHOT_SECONDS` | `5` | JPEG cadence |
| `KV_SEGMENT_SECONDS` | `170` | screenrecord segment cap (fallback only) |
| `KV_UDP` | `127.0.0.1:5011` | go2rtc input |
| `KV_STALL_SECONDS` | `15` | "no data" threshold before a restart |

Other knobs read by the pipeline: `KV_SERIAL`, `KV_SCRCPY`, `KV_ADB`,
`KV_FFMPEG`, `KV_ADB_SERVER`, `KV_LAUNCH_CAMERA`, `KV_CAMERA_ACTIVITY`,
`KV_UNLOCK_SWIPE`, `KV_CAMERA_DISPLAY`.

`/state` contract: `online` (bool), `captured_fps`, `device_state`
(`device`/`unauthorized`/`none`), `frame_age`, `snapshot_age`, `pipeline_pid`,
`uptime`, `updated`.

## Layout and install

This repo is the running code. The services execute it through symlinks, not
through copies:

```
/usr/local/bin/klanker-vision-pipeline  -> <repo>/src/klanker-vision-pipeline
/usr/local/bin/klanker-vision-watchdog  -> <repo>/src/klanker-vision-watchdog
/usr/local/sbin/go2rtc-watchdog.sh      -> <repo>/src/go2rtc-watchdog.sh
```

The units and nginx site are **templates** (`@KV_USER@`, `@KV_HOME@`,
`@KV_DIR@`, `@GO2RTC@`); `install.sh` renders them from the invoking user, so the
repo itself contains no personal paths. Set `KV_USER`, `KV_HOME`, `KV_DIR` or
`GO2RTC` to override.

One-time setup as root:

```sh
sudo ./install.sh
```

It creates those symlinks, installs the units, enables the timers, installs the
nginx site and reloads nginx. It does **not** touch Klipper, Moonraker or the
printer config.

Day to day, after `git pull`:

```sh
sudo ./deploy.sh          # relink + restart klanker-vision
```

Because root executes files from this repo, keep the working tree clean and
owned by the deploy user. Runtime state stays in
`~/klanker-vision` (`state.json`, `snapshot.jpg`, `hls/`,
`live.mkv`) and is git-ignored.

## Known issues / design notes

- **Logical camera lens switching.** On the Fold 7, Camera2 id `0` is a logical
  device backed by three physical sensors (main 6.25 mm, ultrawide 2.2 mm, tele
  7 mm). Samsung's SAT/adaptive-lens logic can hop between them — and AF hunts —
  producing sudden reframes. The HAL logs
  `GetActiveCameraMaskBasedOnSAT() Failed to get adaptiveLensMode VendorTag`.
  Pin a physical sensor instead: `KV_CAMERA_ID=3` is the ultrawide, fixed focus,
  no handoff (wider FOV, more distortion).
- **go2rtc producer stalls.** The `exec:ffmpeg … -f rtsp {output}` source can die
  while still holding UDP :5011, leaving players on a stale buffer (symptom: a
  stream that is a minute behind, then freezes). `go2rtc-watchdog.sh` detects a
  non-advancing `bytes_recv` with consumers attached and restarts go2rtc.
- **No transcode.** Both UDP and HLS are `-c:v copy`; the phone's hardware
  encoder does the work. There is no GPU in the container, and none is needed
  for this path.
- **HLS vs MSE latency.** HLS is inherently ~2 s behind the live edge; the cam
  page uses go2rtc MSE, whose extra buffering lives in the browser. Reload the
  page if it drifts; the server-side path is live at 30 fps.
- The pipeline is a supervisor: if scrcpy exits, it restarts both source and
  ffmpeg together because the Matroska FIFO cannot survive half a pipeline.

## License

MIT - see [LICENSE](LICENSE).
