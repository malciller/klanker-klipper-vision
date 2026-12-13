# klanker-klipper-vision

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

nginx (`nginx/klanker-klipper-vision`) listens on **:8080** and serves the same
directory statically: `/state` → `state.json`, `/snapshot` → `snapshot.jpg`,
`/hls/` → the HLS playlist. The cam tab embeds
go2rtc's player (MSE) and health-checks `/cam-state`.

## Components

| file | role |
|---|---|
| `src/klanker-klipper-vision-pipeline` | supervisor: adb/device handling, scrcpy or screenrecord source, ffmpeg tee, state publishing, HLS/JPEG cadence |
| `src/klanker-klipper-vision-watchdog` | oneshot check called by a 2-minute timer; restarts the pipeline after 3 consecutive stale states |
| `src/go2rtc-watchdog.sh` | oneshot check called every 30 s; restarts go2rtc when consumers are attached but the producer byte counter stops advancing |
| `systemd/klanker-klipper-vision.service.in` | the pipeline unit (root, `KV_*` environment) |
| `systemd/klanker-klipper-vision-watchdog.{service,timer}` | staleness watchdog |
| `systemd/go2rtc.service.in` | go2rtc on :1984 (API), :8554 (RTSP), :8555 (WebRTC) |
| `systemd/go2rtc-watchdog.{service,timer}` | producer-stall watchdog |
| `go2rtc/go2rtc.yaml` | stream `printer` = `exec:ffmpeg -i udp://127.0.0.1:5011 -c copy -f rtsp {output}` |
| `web/cam/index.html` | standalone cam page: go2rtc MSE player + state/health wrapper |
| `nginx/klanker-klipper-vision` | :8080 static API for `/state`, `/snapshot`, `/hls/` |

## Environment (pipeline unit)

| var | default | meaning |
|---|---|---|
| `KV_DIR` | `~/klanker-klipper-vision` | runtime dir: `state.json`, `snapshot.jpg`, `hls/`, `live.mkv` |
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

## Cam page embed modes

The cam page has two layouts and the embedder chooses one explicitly:

| URL | Use |
|---|---|
| `/cam/?ui=full` | Klanker **Cam** tab and direct browser opens (HUD + console) |
| `/cam/?ui=mini` | Mainsail dashboard webcam widget (video only) |

Do **not** infer this from `innerWidth`/`innerHeight`: a phone showing the full
page is small, and a dashboard widget on a desktop can be wide. If no `ui`
parameter is present, a framed page falls back to `mini` (legacy dashboard
embeds) and an unframed page defaults to `full`.

Mainsail's webcam `stream_url` should therefore be:

```ini
[webcam printer]
service: iframe
stream_url: /cam/?ui=mini&v=5
```

The shell's Cam tab uses `/cam/?ui=full&v=5`.

## Layout and install

This repo is the running code. The services execute it through symlinks, not
through copies:

```
/usr/local/bin/klanker-klipper-vision-pipeline  -> <repo>/src/klanker-klipper-vision-pipeline
/usr/local/bin/klanker-klipper-vision-watchdog  -> <repo>/src/klanker-klipper-vision-watchdog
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

`install.sh` is also the migration path. It deletes every artefact of the
project's old `klanker-vision` name — units, drop-in dir, `/usr/local` symlinks,
stale `.pyc`, nginx site — and moves the runtime dir instead of leaving a second
copy, so a re-run always converges on exactly one installed pipeline.

Day to day, after `git pull`:

```sh
sudo ./deploy.sh          # relink + restart klanker-klipper-vision
```

Because root executes files from this repo, keep the working tree clean and
owned by the deploy user. Runtime state stays in
`~/klanker-klipper-vision` (`state.json`, `snapshot.jpg`, `hls/`,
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
