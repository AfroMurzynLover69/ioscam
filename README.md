# IOSCAM

Standalone iOS camera streamer for Iriun Webcam.

- Video modes: 1280x720 at 30 fps / 300 Mb/s (720p30, default on a fresh install), 1920x1080 at 30 fps / 300 Mb/s, 1280x720 at 60 fps / 150 Mb/s, 1920x1080 at 60 fps / 10 Mb/s, 3840x2160 at 30 fps / 60 Mb/s and 3840x2160 at 60 fps / 5 Mb/s (selectable in Settings or via `GET /camera?resolution=720p30|720p60|1080p30|1080p60|4k30|4k60`; the choice is persisted and restarts the stream)
- Camera settings are left to iPhone's native auto: only the format + 30/60 fps are set; AF/AE/AWB auto, HDR/EDR auto, Low Light auto, zoom 1x and stabilization follow iOS defaults (`GET /camera?...` can still override live)
- Orientation: locked to horizontal (16:9). The UI is landscape-only and the camera rotation angle is fixed to 0/180, so turning the phone to portrait does not rotate the stream
- Low-latency frame delivery with a one-frame in-flight limit
- Microphone audio: enabled by default and switchable in Settings, mono PCM s16le 48 kHz captured with `AVAudioEngine` and sent to our `IriunCamPC` receiver (packet type `0x0C`), which feeds `iriuna0.sys` (`Microphone (Iriun Webcam)`) directly. Audio uses a **dedicated TCP channel on port 4701** so 4K video frames cannot block it (fallback: the same TCP stream as video on 4699 when no dedicated audio client is connected). `GET /mic?on=0|toggle` is rejected
- Compatibility: works with both our `pc/IriunCamPC` receiver (handshake v2, camera + microphone) and the original **Iriun Webcam** PC client (legacy protocol, video only; audio `0x0C` is sent only to v2 clients)
- Native iOS camera image processing only: no software beauty filters, frames go straight from the camera to the HEVC encoder
- HTTP command API on port 4700, enabled by default and switchable in Settings (no web panel)
- Multiple video clients are supported. Video is encoded once and shared across receivers. Each receiver has a bounded send queue; slow receivers may skip frames until the next keyframe. Encoding is idle when there are no video receivers. Network bandwidth still grows with the number of receivers.
- Auto bitrate runs from 5 to 1000 Mb/s. The selected bitrate is the ceiling: sustained congestion detected through receiver queue pressure and skipped frames lowers the encoder bitrate in 10% steps (down to 5 Mb/s), then raises it in small steps after the queues clear. `/status` reports `bitrate.effectiveMbps` and `metrics.encoderTargetMbps`. TCP is used for compatibility with Iriun receivers.

Exposure, focus and white balance are left to iOS native automatic modes (the app does not force EV bias, HDR or face-driven AE). Manual overrides are still available through the local API, e.g. `GET /camera?exposureBias=-0.3` if highlights need protection; their state is visible in `GET /status` under `camera`.

## Control and debug API

Use the API directly from an HTTP client or shell; the web panel is disabled:

| Endpoint | Action |
| --- | --- |
| `GET /health`, `GET /status`, `GET /logs`, `GET /snapshot` | Connection check, full stream/camera state (incl. per-frame timing: `encodeMs`, `encodeMsMax`, `submitMs`, `sendMs`, `frameKB`), recent logs, latest camera frame as JPEG |
| `GET /diag` | Diagnostic test: permissions, active camera format (binned/FOV/fps ranges), list of 720p/1080p/4K formats, `systemPressureState`, encoder health, FPS vs target, mic, connected clients; returns `checks`, `issues`, `ok`. The same test is available in Settings → „Uruchom test diagnostyczny” |
| `GET /ratecontrol?mode=...` | VideoToolbox rate control mode: `std_cbr` (default: standard RC + ConstantBitRate; no ~110 Mb/s 720p60 cap, ~12.7 ms latency), `std_abr` (standard RC + AverageBitRate, no DataRateLimits), `std_abr_limit`, `ll_abr_limit` (old low-latency + AverageBitRate + DataRateLimits, capped ~110 Mb/s at 720p60), `ll_abr`, `ll_cbr`. Restarts the stream and is persisted |
| `GET /camera` | Zoom, focus, exposure, white-balance and torch state |
| `GET /camera?zoom=1.5` | Change digital zoom |
| `GET /camera?focus=continuous` | Enable continuous autofocus; `focus=locked&focusLens=0.4` sets manual focus |
| `GET /camera?exposure=continuous&exposureBias=0` | Exposure mode and EV compensation |
| `GET /camera?temperature=5000&tint=0` or `GET /camera?wb=auto` | Lock white balance or return to automatic |
| `GET /camera?torch=toggle` | Toggle the torch; `torch=on&torchLevel=0.5` sets its level |
| `GET /camera?resolution=720p30`, `720p60`, `1080p30`, `1080p60`, `4k30` or `4k60` | Switch video mode (1080p30 300 Mb/s, 720p30 300 Mb/s [default], 720p60 150 Mb/s, 1080p60 10 Mb/s, 4K30 60 Mb/s, 4K60 5 Mb/s; `4k` = `4k60`); restarts the stream and is saved across launches |
| `GET /camera?stabilization=off&hdr=off&lowLight=on` | Change stabilization, HDR, and Low Light boost |
| `GET /camera?reset=1` | Restore continuous AF/AE/AWB, default exposure bias, 1× zoom, torch off, HDR on (when supported), and stabilization off |
| `GET /bitrate?mbps=20` | Change bitrate |

### TCP ports

| Port | Direction | Content |
| --- | --- | --- |
| 4699 | phone ↔ PC | Iriun handshake (`0x03`), `0x04` format request, `0x0B` start/keyframe, `0x0A` format, `0x08` HEVC frame (`float pts` + Annex B); legacy audio `0x0C` fallback |
| 4701 | PC → phone listens | dedicated audio-only channel; phone pushes `0x0C` (`float pts` + mono PCM s16le 48 kHz) packets. Used when an audio client from the same host is connected; keeps audio smooth at 4K30 |

| `GET /keyframe`, `GET /stream?action=restart` | Request an HEVC keyframe or restart streaming |

Microphone and API switches are available only in the app Settings. Both default to on. On the first launch of this version, the video profile is set to 720p30 at 300 Mb/s. Later changes are saved. The API status includes `captureRunning`, `streaming` and `transmissionPaused`. With no video client, encoding is idle, so FPS benchmarks need a connected receiver.

This HTTP API is intended for the local Wi-Fi network and has no authentication. Do not expose port 4700 to the internet. No SSH connection is needed.

Build an unsigned IPA from WSL Debian with:

```bash
bash scripts/build.sh
```

The build script writes `xtool/IOSCAM.ipa`. Build output and the IPA are ignored by Git.
