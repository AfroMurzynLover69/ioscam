#!/usr/bin/env python3
"""pc_receiver.py - odbiornik Iriun V2 w Pythonie (CLI) zamiast IriunWebcam.exe.

Laczy sie do iPhone po TCP 4699 (protokol Iriun), dekoduje HEVC przez PyAV,
pokazuje statystyki na zywo w terminalu i pozwala sterowac telefonem komendami
CLI (torch, bitrate, stabilizacja, status, logi). Zadnego HTTP serwera ani
panelu WWW - wszystko robimy z konsoli.

Przyklady:
  python scripts/pc_receiver.py 192.168.0.189
  python scripts/pc_receiver.py 192.168.0.189 --kill-iriun
  python scripts/pc_receiver.py 192.168.0.189 --preview
  python scripts/pc_receiver.py 192.168.0.189 --test 2 --warmup 2
  python scripts/pc_receiver.py 192.168.0.189 --duration 15 --csv pomiar.csv

Komendy w CLI (wpisz help):
  status | logs [N] | torch on|off|toggle | bitrate <Mb/s> | stab auto|off|standard|cinematic
  latency [N] | quit
"""
from __future__ import annotations

import argparse
import csv
import json
import os
import queue
import socket
import statistics
import struct
import subprocess
import sys
import threading
import time
import urllib.request

import av
import numpy as np

try:
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
except Exception:
    pass

_print_lock = threading.Lock()
PKT_VIDEO = 0x08
PKT_FORMAT = 0x0A
KEY_NALS = (16, 17, 18, 19, 20, 21, 32, 33, 34)


def log(msg: str) -> None:
    with _print_lock:
        print(msg, flush=True)


class Stopped(Exception):
    pass


# ----------------------------- telefon: API (tylko sterowanie) -----------------------------

def api_call(host: str, port: int, path: str, timeout: float = 2.0):
    """Wywoluje API telefonu; zwraca (json, czas_ms)."""
    url = f"http://{host}:{port}{path}"
    t0 = time.perf_counter()
    with urllib.request.urlopen(url, timeout=timeout) as r:
        raw = r.read().decode("utf-8", "replace")
    dt = (time.perf_counter() - t0) * 1000.0
    try:
        data = json.loads(raw)
    except Exception:
        data = {"raw": raw}
    return data, dt


# ----------------------------- strumien TCP 4699 -----------------------------

def pkt(t: int) -> bytes:
    return bytes([4, 0, 0, t])


def nal_types(data: bytes):
    types = []
    pos = 0
    n = len(data)
    while True:
        i = data.find(b"\x00\x00\x01", pos)
        if i < 0:
            break
        j = i + 3
        if j < n:
            types.append((data[j] >> 1) & 0x3F)
        pos = j
    return types


def is_key(data: bytes) -> bool:
    return any(t in KEY_NALS for t in nal_types(data))


def read_exact(sock: socket.socket, n: int, stop: threading.Event) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        if stop.is_set():
            raise Stopped()
        sock.settimeout(0.25)
        try:
            chunk = sock.recv(n - len(buf))
        except socket.timeout:
            continue
        except OSError:
            if stop.is_set():
                raise Stopped()
            raise
        if not chunk:
            raise ConnectionError("peer closed")
        buf.extend(chunk)
    return bytes(buf)


# ----------------------------- stan wspolny -----------------------------

class State:
    def __init__(self, preview: bool):
        self.lock = threading.Lock()
        self.stop = threading.Event()
        self.started = time.perf_counter()
        self.preview = preview
        self.connected = False
        self.conn_error = None
        self.format = None
        self.raw_frames = []       # (t_arrival, size, is_key, pts)
        self.samples = []          # slowniki: seq, arrival, pts, key, size, dec_start, decoded, ...
        self.decode_errors = 0
        self.skipped_no_key = 0
        self.no_output = 0
        self.other_packets = {}
        self.conn_t = None
        self.first_frame_t = None
        self.first_key_t = None
        self.sock = None
        self.dec_q: queue.Queue = queue.Queue()
        self.preview_q: queue.Queue = queue.Queue(maxsize=1) if preview else None
        self.last_status = None
        self.last_status_t = 0.0
        self.torch_results = []
        self.testing = False
        self.api_enabled = True


def shutdown(state: State) -> None:
    state.stop.set()
    with state.lock:
        s = state.sock
    if s is not None:
        try:
            s.shutdown(socket.SHUT_RDWR)
        except Exception:
            pass
        try:
            s.close()
        except Exception:
            pass


# ----------------------------- watek odbiorcy TCP -----------------------------

def receiver_thread(state: State, host: str, port: int) -> None:
    sock = None
    try:
        sock = socket.create_connection((host, port), timeout=3)
        sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        t_conn = time.perf_counter()
        with state.lock:
            state.sock = sock
            state.connected = True
            state.conn_t = t_conn
        log(f"[RECV] Polaczono z {host}:{port} - klient wideo (bez Iriun)")
        sock.sendall(pkt(0x04))
        sock.sendall(pkt(0x0B))

        seq = 0
        while not state.stop.is_set():
            head = read_exact(sock, 4, state.stop)
            t_arr = time.perf_counter()
            ln = head[0] | (head[1] << 8) | (head[2] << 16)
            typ = head[3]
            if ln < 4 or ln > 16 * 1024 * 1024:
                raise ValueError(f"zla dlugosc pakietu {ln} typ=0x{typ:02X}")
            payload = read_exact(sock, ln - 4, state.stop) if ln > 4 else b""

            if typ == PKT_FORMAT and len(payload) >= 20:
                ver, flags, w, h, fps_bits = struct.unpack_from("<IIIII", payload, 0)
                fps = struct.unpack("<f", struct.pack("<I", fps_bits))[0]
                fmt = {"width": w, "height": h, "fps": fps, "version": hex(ver), "flags": flags}
                with state.lock:
                    state.format = fmt
                log(f"[RECV] Format z telefonu: {w}x{h} @ {fps:g} fps (ver={hex(ver)}, flags={flags})")
            elif typ == PKT_VIDEO and len(payload) >= 4:
                pts = struct.unpack_from("<f", payload, 0)[0]
                data = payload[4:]
                key = is_key(data)
                seq += 1
                with state.lock:
                    state.raw_frames.append((t_arr, len(data), key, pts))
                    if state.first_frame_t is None:
                        state.first_frame_t = t_arr
                    if key and state.first_key_t is None:
                        state.first_key_t = t_arr
                state.dec_q.put((seq, t_arr, pts, key, data, len(data)))
                if seq == 1:
                    nals = nal_types(data)
                    log(f"[RECV] Pierwsza klatka wideo: key={key} NAL={nals[:8]} rozmiar={len(data) / 1024:.1f} kB")
            else:
                tag = f"0x{typ:02X}"
                with state.lock:
                    state.other_packets[tag] = state.other_packets.get(tag, 0) + 1
    except Stopped:
        pass
    except Exception as e:
        if not state.stop.is_set():
            with state.lock:
                state.conn_error = f"{type(e).__name__}: {e}"
            log(f"[RECV] Blad strumienia: {type(e).__name__}: {e}")
    finally:
        with state.lock:
            state.connected = False
            state.sock = None
        if sock is not None:
            try:
                sock.close()
            except Exception:
                pass
        state.stop.set()


# ----------------------------- dekoder HEVC (PyAV) -----------------------------

def make_decoder():
    ctx = av.CodecContext.create("hevc", "r")
    try:
        ctx.flags |= av.codec.context.Flags.low_delay
    except Exception:
        pass
    return ctx


def decoder_thread(state: State) -> None:
    ctx = None
    need_key = True
    error_logs = 0
    while True:
        try:
            item = state.dec_q.get(timeout=0.1)
        except queue.Empty:
            if state.stop.is_set():
                break
            continue
        if item is None:
            break
        seq, arrival, pts, key, data, size = item
        if need_key:
            if not key:
                with state.lock:
                    state.skipped_no_key += 1
                continue
            ctx = make_decoder()
            need_key = False
        if ctx is None:
            ctx = make_decoder()

        t0 = time.perf_counter()
        try:
            frames = ctx.decode(av.Packet(data))
        except Exception as e:
            with state.lock:
                state.decode_errors += 1
            if error_logs < 3:
                error_logs += 1
                log(f"[DEC] Blad dekodowania (seq={seq}, key={key}): {type(e).__name__}: {e}")
            need_key = True
            ctx = None
            continue
        t1 = time.perf_counter()

        if not frames:
            with state.lock:
                state.no_output += 1
            continue

        for f in frames:
            if state.preview:
                arr = f.to_ndarray(format="bgr24")
                br = float(arr[::8, ::8, 1].mean())
            else:
                arr = f.to_ndarray(format="gray")
                br = float(arr[::8, ::8].mean())
            t2 = time.perf_counter()
            sample = {
                "seq": seq,
                "arrival": arrival,
                "pts": pts,
                "key": key,
                "size": size,
                "dec_start": t0,
                "decoded": t2,
                "decode_ms": (t1 - t0) * 1000.0,
                "conv_ms": (t2 - t1) * 1000.0,
                "brightness": br,
                "shown": None,
                "shown_ms": None,
            }
            with state.lock:
                state.samples.append(sample)
            if state.preview_q is not None:
                put_latest(state.preview_q, (sample, arr))
            del arr


def put_latest(q: queue.Queue, item) -> None:
    while True:
        try:
            q.put_nowait(item)
            return
        except queue.Full:
            try:
                q.get_nowait()
            except queue.Empty:
                pass


# ----------------------------- podglad (opcjonalny, --preview) -----------------------------

def preview_loop(state: State, scale: float) -> None:
    import cv2

    win = "IriunV2 PC receiver"
    cv2.namedWindow(win, cv2.WINDOW_NORMAL)
    size_set = False
    while not state.stop.is_set():
        try:
            item = state.preview_q.get(timeout=0.1)
        except queue.Empty:
            if cv2.waitKey(1) & 0xFF in (27, ord("q")):
                shutdown(state)
            continue
        sample, bgr = item
        h, w = bgr.shape[:2]
        if scale != 1.0:
            small = cv2.resize(bgr, (int(w * scale), int(h * scale)), interpolation=cv2.INTER_AREA)
        else:
            small = bgr
        if not size_set:
            cv2.resizeWindow(win, small.shape[1], small.shape[0])
            size_set = True
        cv2.imshow(win, small)
        key = cv2.waitKey(1) & 0xFF
        t_shown = time.perf_counter()
        with state.lock:
            sample["shown"] = t_shown
            sample["shown_ms"] = (t_shown - sample["arrival"]) * 1000.0
        if key in (27, ord("q")):
            shutdown(state)
        try:
            if cv2.getWindowProperty(win, cv2.WND_PROP_VISIBLE) < 1:
                shutdown(state)
        except Exception:
            shutdown(state)
    try:
        cv2.destroyAllWindows()
    except Exception:
        pass


# ----------------------------- statystyki na zywo -----------------------------

def pct(values, p: float) -> float:
    if not values:
        return 0.0
    s = sorted(values)
    k = (len(s) - 1) * p / 100.0
    f = int(k)
    c = min(f + 1, len(s) - 1)
    if f == c:
        return s[f]
    return s[f] + (s[c] - s[f]) * (k - f)


def stats_loop(state: State, args) -> None:
    raw_idx = 0
    sample_idx = 0
    prev_arrival = None
    last_print = time.perf_counter()
    while not state.stop.wait(0.2):
        now = time.perf_counter()
        if now - last_print < args.stats_interval:
            continue
        elapsed = now - last_print
        last_print = now

        with state.lock:
            raw_new = state.raw_frames[raw_idx:]
            raw_idx = len(state.raw_frames)
            samples_new = state.samples[sample_idx:]
            sample_idx = len(state.samples)
            qsize = state.dec_q.qsize()
            testing = state.testing

        arrivals = [r[0] for r in raw_new]
        gaps = []
        if arrivals:
            prev = prev_arrival if prev_arrival is not None else arrivals[0]
            for t in arrivals:
                gaps.append((t - prev) * 1000.0)
                prev = t
            prev_arrival = prev
        mbps = sum(r[1] for r in raw_new) * 8.0 / max(elapsed, 1e-6) / 1_000_000.0
        decs = [s["decode_ms"] for s in samples_new]
        pipes = [(s["decoded"] - s["arrival"]) * 1000.0 for s in samples_new]
        shows = [s["shown_ms"] for s in samples_new if s["shown_ms"] is not None]

        status = None
        if state.api_enabled and not testing:
            try:
                status, _ = api_call(args.host, args.api_port, "/status", timeout=0.6)
                with state.lock:
                    state.last_status = status
                    state.last_status_t = time.perf_counter()
            except Exception:
                status = None

        line = (
            f"[{now - state.started:6.1f}s] RX {len(raw_new) / max(elapsed, 1e-6):5.1f} fps "
            f"{mbps:5.1f} Mb/s | gap sr {statistics.mean(gaps) if gaps else 0:4.1f} "
            f"p95 {pct(gaps, 95):4.1f} max {max(gaps) if gaps else 0:5.1f} ms | "
            f"dec sr {statistics.mean(decs) if decs else 0:4.1f} max {max(decs) if decs else 0:4.1f} ms | "
            f"recv->dec sr {statistics.mean(pipes) if pipes else 0:4.1f} p95 {pct(pipes, 95):4.1f} ms | q {qsize}"
        )
        if shows:
            line += f" | recv->show sr {statistics.mean(shows):4.1f} ms"
        if status:
            m = status.get("metrics", {})
            nclients = len(status.get("clients", []) or [])
            line += (
                f" | telefon {m.get('fpsEncoded', 0):.1f} fps lat={m.get('latencyMs', 0):.1f} ms "
                f"{m.get('mbps', 0):.1f} Mb/s klientow={nclients}"
            )
        log(line)


# ----------------------------- pomiar latencji (latarka) -----------------------------

def torch_pulse_test(state: State, args, cycles: int):
    if not state.api_enabled:
        log("[TEST] API telefonu jest wylaczone (--no-api)")
        return []
    if state.testing:
        log("[TEST] Test juz trwa")
        return []
    state.testing = True
    results = []
    try:
        try:
            _, dt = api_call(args.host, args.api_port, "/torch?on=0", timeout=2.0)
            log(f"[TEST] Torch OFF na start (API {dt:.0f} ms)")
        except Exception as e:
            log(f"[TEST] Nie moge wylaczyc latarki: {e}")
            return []
        time.sleep(0.9)

        on_s = args.pulse_on_ms / 1000.0
        gap_s = args.pulse_gap_ms / 1000.0

        for cyc in range(1, cycles + 1):
            t_now = time.perf_counter()
            with state.lock:
                bl = [s["brightness"] for s in state.samples if t_now - 0.5 <= s["decoded"] <= t_now]
            if not bl:
                log("[TEST] Brak zdekodowanych klatek - nie moge zmierzyc jasnosci")
                break
            base0 = statistics.median(bl)
            noise0 = statistics.pstdev(bl) if len(bl) > 2 else 0.5

            log(f"[TEST] === Cykl {cyc}/{cycles} (baza {base0:.1f}, szum {noise0:.2f}) ===")
            t_before = time.perf_counter()
            try:
                _, on_api_ms = api_call(args.host, args.api_port, "/torch?on=1", timeout=2.0)
            except Exception as e:
                log(f"[TEST] Blad /torch on: {e}")
                break
            t_after = time.perf_counter()
            time.sleep(on_s)

            t_off_before = time.perf_counter()
            try:
                _, off_api_ms = api_call(args.host, args.api_port, "/torch?on=0", timeout=2.0)
            except Exception as e:
                log(f"[TEST] Blad /torch off: {e}")
                break
            t_off_after = time.perf_counter()
            time.sleep(gap_s)
            t_end = time.perf_counter()

            with state.lock:
                ss = [dict(s) for s in state.samples if t_before - 0.4 <= s["decoded"] <= t_end]

            pre = [s["brightness"] for s in ss if s["decoded"] < t_before - 0.02]
            if len(pre) >= 3:
                base = statistics.median(pre)
                noise = statistics.pstdev(pre)
            else:
                base, noise = base0, noise0
            low = max(2.0, 4.0 * noise)
            high = max(6.0, 8.0 * noise)

            after_on = [s for s in ss if s["decoded"] >= t_before]
            bright_window = [s["brightness"] for s in ss if t_after + 0.15 <= s["decoded"] <= t_off_before - 0.02]
            on_peak = max(bright_window) if bright_window else max((s["brightness"] for s in after_on), default=base)

            on_low = next((s for s in after_on if s["brightness"] > base + low), None)
            on_high = next((s for s in after_on if s["brightness"] > base + high), None)
            half_thr = base + 0.5 * (on_peak - base)
            on_half = next((s for s in after_on if s["brightness"] >= half_thr), None) if on_peak > base + low else None

            after_off = [s for s in ss if s["decoded"] >= t_off_before]
            off_change = None
            off_back = None
            if on_peak > base + low:
                drop_thr = max(low, 0.4 * (on_peak - base))
                off_change = next((s for s in after_off if s["brightness"] < on_peak - drop_thr), None)
                off_back = next((s for s in after_off if s["brightness"] < base + low), None)

            def lat(s, t0):
                return (s["decoded"] - t0) * 1000.0 if s is not None else None

            def pipe(s):
                return (s["decoded"] - s["arrival"]) * 1000.0 if s is not None else None

            def fmt(v, suffix=" ms"):
                return f"{v:.0f}{suffix}" if v is not None else "brak"

            log(
                f"[TEST] API: ON {on_api_ms:.0f} ms, OFF {off_api_ms:.0f} ms | "
                f"baza {base:.1f} +- {noise:.2f}, progi low={low:.1f} high={high:.1f}, jasnosc po ON={on_peak:.1f}"
            )
            if on_low is not None:
                log(
                    f"[TEST] ON  pierwsza zmiana: +{fmt(lat(on_low, t_before))} od startu API "
                    f"(+{fmt(lat(on_low, t_after))} od konca API), jasnosc={on_low['brightness']:.1f}, "
                    f"recv->dec={fmt(pipe(on_low))}"
                )
            else:
                log("[TEST] ON  pierwsza zmiana: BRAK (latarka nie swieci w kadr?)")
            if on_high is not None:
                log(f"[TEST] ON  wyrazna zmiana:  +{fmt(lat(on_high, t_before))} od startu API "
                    f"(+{fmt(lat(on_high, t_after))} od konca API), jasnosc={on_high['brightness']:.1f}")
            if on_half is not None:
                log(f"[TEST] ON  polowa zmiany:   +{fmt(lat(on_half, t_before))} od startu API "
                    f"(+{fmt(lat(on_half, t_after))} od konca API)")
            if off_change is not None:
                log(f"[TEST] OFF pierwsza zmiana: +{fmt(lat(off_change, t_off_before))} od startu API "
                    f"(+{fmt(lat(off_change, t_off_after))} od konca API), jasnosc={off_change['brightness']:.1f}")
            else:
                log("[TEST] OFF pierwsza zmiana: BRAK")
            if off_back is not None:
                log(f"[TEST] OFF powrot do bazy:  +{fmt(lat(off_back, t_off_before))} od startu API")

            show = [s for s in after_on if lat(s, t_before) <= max(650.0, (lat(on_high, t_before) or 0.0) + 120.0)][:14]
            if show:
                log("[TEST] klatki po ON (ms od startu API | jasnosc | recv->dec):")
                for s in show:
                    log(f"[TEST]   +{lat(s, t_before):6.0f} ms  {s['brightness']:6.1f}  {pipe(s):4.1f} ms")

            results.append({
                "cycle": cyc,
                "on_api_ms": on_api_ms,
                "off_api_ms": off_api_ms,
                "base": base,
                "noise": noise,
                "on_peak": on_peak,
                "on_low_ms": lat(on_low, t_before),
                "on_low_ms_after_api": lat(on_low, t_after),
                "on_high_ms": lat(on_high, t_before),
                "on_half_ms": lat(on_half, t_before),
                "off_change_ms": lat(off_change, t_off_before),
                "off_change_ms_after_api": lat(off_change, t_off_after),
                "off_back_ms": lat(off_back, t_off_before),
                "pipe_on_low_ms": pipe(on_low),
            })
            state.torch_results.append(results[-1])

        if results:
            lows = [r["on_low_ms"] for r in results if r["on_low_ms"] is not None]
            halves = [r["on_half_ms"] for r in results if r["on_half_ms"] is not None]
            highs = [r["on_high_ms"] for r in results if r["on_high_ms"] is not None]
            offs = [r["off_change_ms"] for r in results if r["off_change_ms"] is not None]
            if lows:
                log(f"[TEST] SREDNIO ON pierwsza zmiana: {statistics.mean(lows):.0f} ms "
                    f"(min {min(lows):.0f}, max {max(lows):.0f}, n={len(lows)}) - od startu zapytania API")
            if highs:
                log(f"[TEST] SREDNIO ON wyrazna zmiana:  {statistics.mean(highs):.0f} ms")
            if halves:
                log(f"[TEST] SREDNIO ON polowa zmiany:   {statistics.mean(halves):.0f} ms")
            if offs:
                log(f"[TEST] SREDNIO OFF pierwsza zmiana: {statistics.mean(offs):.0f} ms")
            pipes = [r["pipe_on_low_ms"] for r in results if r["pipe_on_low_ms"] is not None]
            if pipes:
                log(f"[TEST] Pipeline PC (recv->zdekodowana klatka) w momencie zmiany: "
                    f"{statistics.mean(pipes):.1f} ms")
        return results
    finally:
        try:
            api_call(args.host, args.api_port, "/torch?on=0", timeout=2.0)
        except Exception:
            pass
        state.testing = False


# ----------------------------- CLI -----------------------------

HELP = """Komendy CLI:
  help                         - ta pomoc
  status                       - pelny status telefonu (API 4700)
  logs [N]                     - ostatnie N logow telefonu (domyslnie 15)
  torch on|off|toggle          - latarka telefonu
  bitrate <Mb/s>               - zmiana bitrate w locie (testowo)
  stab off|auto|standard|cinematic - zmiana stabilizacji w locie
  latency [N]                  - test latarki: telefon->PC (domyslnie 2 cykle)
  quit                         - koniec
"""


def print_phone_status(st: dict, api_ms: float) -> None:
    m = st.get("metrics", {}) or {}
    br = st.get("bitrate", {}) or {}
    mode = st.get("mode", {}) or {}
    clients = st.get("clients", []) or []
    log(
        f"[API {api_ms:.0f} ms] {mode.get('key', '?')} | streaming={st.get('streaming')} dim={st.get('dimmed')} "
        f"| bitrate runtime={br.get('runtimeMbps')} fixed={br.get('fixedMbps')} Mb/s"
    )
    log(
        f"[API] fpsEnc={m.get('fpsEncoded', 0):.1f} fpsCam={m.get('fpsCamera', 0):.1f} "
        f"latApp={m.get('latencyMs', 0):.1f} ms mbps={m.get('mbps', 0):.1f} "
        f"cpu={m.get('cpuPct', 0):.0f}% ram={m.get('ramUsedMB', 0):.0f}/{m.get('ramTotalMB', 0):.0f} MB "
        f"thermo={m.get('thermal', '?')}"
    )
    for c in clients:
        log(f"[API] klient {c.get('peer')} video={c.get('video')} frames={c.get('sentFrames')} inFlight={c.get('inFlight')}")
    hw = st.get("encoder", {}) or {}
    log(f"[API] enkoder: hardware={hw.get('hardware')} codec={hw.get('codec')} profile={hw.get('profile')}")


def handle_command(line: str, state: State, args) -> None:
    parts = line.strip().split()
    if not parts:
        return
    cmd = parts[0].lower()
    if cmd in ("quit", "exit", "q"):
        shutdown(state)
        return
    if cmd in ("help", "?", "h"):
        log(HELP.rstrip())
        return
    if cmd in ("status", "st"):
        if not state.api_enabled:
            log("API telefonu wylaczone (--no-api)")
            return
        try:
            st, dt = api_call(args.host, args.api_port, "/status")
            print_phone_status(st, dt)
        except Exception as e:
            log(f"Blad API /status: {e}")
        return
    if cmd == "logs":
        if not state.api_enabled:
            log("API telefonu wylaczone (--no-api)")
            return
        n = int(parts[1]) if len(parts) > 1 and parts[1].isdigit() else 15
        try:
            data, dt = api_call(args.host, args.api_port, "/logs")
            lines = data.get("logs", [])
            log(f"[API logs, {dt:.0f} ms] ostatnie {min(n, len(lines))} z {len(lines)}:")
            for ln in lines[-n:]:
                log(f"  {ln}")
        except Exception as e:
            log(f"Blad API /logs: {e}")
        return
    if cmd == "torch":
        if not state.api_enabled:
            log("API telefonu wylaczone (--no-api)")
            return
        val = parts[1].lower() if len(parts) > 1 else "toggle"
        mapping = {"on": "1", "1": "1", "off": "0", "0": "0", "toggle": "toggle"}
        if val not in mapping:
            log("Uzycie: torch on|off|toggle")
            return
        try:
            data, dt = api_call(args.host, args.api_port, f"/torch?on={mapping[val]}")
            log(f"torch {val}: {data} ({dt:.0f} ms)")
        except Exception as e:
            log(f"Blad /torch: {e}")
        return
    if cmd == "bitrate":
        if not state.api_enabled:
            log("API telefonu wylaczone (--no-api)")
            return
        if len(parts) < 2:
            log("Uzycie: bitrate <Mb/s>")
            return
        try:
            mbps = float(parts[1].replace(",", "."))
        except ValueError:
            log("Uzycie: bitrate <Mb/s>")
            return
        try:
            data, dt = api_call(args.host, args.api_port, f"/bitrate?mbps={mbps:g}")
            log(f"bitrate {mbps:g} Mb/s: {data} ({dt:.0f} ms)")
        except Exception as e:
            log(f"Blad /bitrate: {e}")
        return
    if cmd == "stab":
        if not state.api_enabled:
            log("API telefonu wylaczone (--no-api)")
            return
        mode = parts[1].lower() if len(parts) > 1 else "auto"
        if mode not in ("off", "auto", "standard", "cinematic"):
            log("Uzycie: stab off|auto|standard|cinematic")
            return
        try:
            data, dt = api_call(args.host, args.api_port, f"/stab?mode={mode}")
            log(f"stab {mode}: {data} ({dt:.0f} ms)")
        except Exception as e:
            log(f"Blad /stab: {e}")
        return
    if cmd in ("latency", "lat", "test"):
        n = 2
        if len(parts) > 1:
            try:
                n = max(1, int(parts[1]))
            except ValueError:
                pass
        threading.Thread(target=torch_pulse_test, args=(state, args, n), daemon=True).start()
        return
    log(f"Nieznana komenda: {cmd} (wpisz help)")


def input_loop(state: State, args) -> None:
    tty = False
    try:
        tty = sys.stdin.isatty()
    except Exception:
        pass
    if tty:
        log("Tryb CLI: wpisz 'help' (komendy), 'quit' aby wyjsc. Ctrl+C tez konczy.")
    while not state.stop.is_set():
        try:
            line = input("iriun> " if tty else "")
        except EOFError:
            break
        except KeyboardInterrupt:
            shutdown(state)
            break
        except Exception:
            break
        if not line.strip():
            continue
        handle_command(line, state, args)


# ----------------------------- Iriun na PC -----------------------------

def iriun_pids():
    if os.name != "nt":
        return []
    try:
        out = subprocess.check_output(
            ["tasklist", "/FI", "IMAGENAME eq IriunWebcam.exe", "/FO", "CSV", "/NH"],
            stderr=subprocess.DEVNULL, timeout=5,
        ).decode("utf-8", "replace")
    except Exception:
        return []
    pids = []
    for line in out.splitlines():
        parts = [x.strip('"') for x in line.split('","')]
        if len(parts) >= 2 and parts[0].lower() == "iriunwebcam.exe":
            try:
                pids.append(int(parts[1]))
            except ValueError:
                pass
    return pids


def handle_existing_iriun(args) -> None:
    pids = iriun_pids()
    if not pids:
        return
    if args.kill_iriun:
        log(f"[PC] Zamykam IriunWebcam.exe (PID {', '.join(map(str, pids))}) - receiver ma byc jedynym klientem")
        try:
            subprocess.run(["taskkill", "/F", "/IM", "IriunWebcam.exe"],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=10)
        except Exception as e:
            log(f"[PC] Nie udalo sie zamknac Iriun: {e}")
        time.sleep(0.5)
    else:
        log(f"[PC] UWAGA: IriunWebcam.exe dziala (PID {', '.join(map(str, pids))}). "
            f"Zamknij go albo uzyj --kill-iriun (dwa strumienie = 2x ruch po Wi-Fi).")


# ----------------------------- podsumowanie koncowe -----------------------------

def print_summary(state: State, args) -> None:
    with state.lock:
        raw = list(state.raw_frames)
        samples = list(state.samples)
        fmt = state.format
        dec_err = state.decode_errors
        skipped = state.skipped_no_key
        no_out = state.no_output
        other = dict(state.other_packets)
        conn_error = state.conn_error
        last_status = state.last_status
        torch_results = list(state.torch_results)
        conn_t = state.conn_t

    log("")
    log("=== PODSUMOWANIE: odbiornik Python zamiast Iriun ===")
    if fmt:
        log(f"Format z telefonu: {fmt['width']}x{fmt['height']} @ {fmt['fps']:g} fps")
    if conn_error:
        log(f"Blad polaczenia: {conn_error}")
    if not raw:
        log("Brak odebranych klatek wideo.")
        return

    arrivals = [r[0] for r in raw]
    sizes = [r[1] for r in raw]
    keys = [r for r in raw if r[2]]
    span = max(arrivals[-1] - arrivals[0], 1e-6)
    gaps = [(arrivals[i + 1] - arrivals[i]) * 1000.0 for i in range(len(arrivals) - 1)]
    key_times = [r[0] for r in keys]
    key_int = [(key_times[i + 1] - key_times[i]) for i in range(len(key_times) - 1)]
    first_key_conn = (state.first_key_t - conn_t) * 1000.0 if (state.first_key_t and conn_t) else None

    log(f"Klatki wideo: odebrane={len(raw)} zdekodowane={len(samples)} | bledy dekodera={dec_err} "
        f"pominiete_przed_key={skipped} brak_wyjscia={no_out}")
    if other:
        log(f"Inne typy pakietow: {other}")
    if first_key_conn is not None:
        log(f"Pierwszy keyframe od polaczenia: +{first_key_conn:.0f} ms")
    log(f"Czas strumienia: {span:.2f} s | FPS: {(len(raw) - 1) / span:.2f} | "
        f"Bitrate: {sum(sizes) * 8 / span / 1_000_000:.2f} Mb/s")
    log(f"Klatki: key={len(keys)} (co ~{statistics.mean(key_int):.2f} s, min {min(key_int) if key_int else 0:.2f}, "
        f"max {max(key_int) if key_int else 0:.2f}) | rozmiar sr {statistics.mean(sizes) / 1024:.1f} kB "
        f"(min {min(sizes) / 1024:.1f}, max {max(sizes) / 1024:.1f})")
    if gaps:
        log(f"Odstepy miedzy klatkami: sr {statistics.mean(gaps):.1f} ms, med {pct(gaps, 50):.1f}, "
            f"p95 {pct(gaps, 95):.1f}, p99 {pct(gaps, 99):.1f}, max {max(gaps):.1f} ms")
        log(f"Zaciny: >40ms={sum(1 for g in gaps if g > 40)}, >80ms={sum(1 for g in gaps if g > 80)}, "
            f">100ms={sum(1 for g in gaps if g > 100)}, >200ms={sum(1 for g in gaps if g > 200)}")

    if samples:
        decs = [s["decode_ms"] for s in samples]
        convs = [s["conv_ms"] for s in samples]
        pipes = [(s["decoded"] - s["arrival"]) * 1000.0 for s in samples]
        waits = [(s["dec_start"] - s["arrival"]) * 1000.0 for s in samples]
        shows = [s["shown_ms"] for s in samples if s["shown_ms"] is not None]
        log(f"Dekodowanie HEVC (PC): sr {statistics.mean(decs):.2f} ms, med {pct(decs, 50):.2f}, "
            f"p95 {pct(decs, 95):.2f}, max {max(decs):.2f} ms")
        log(f"Konwersja klatki: sr {statistics.mean(convs):.2f} ms")
        log(f"Oczekiwanie w kolejce (recv->start dekodera): sr {statistics.mean(waits):.2f}, max {max(waits):.2f} ms")
        log(f"Pipeline PC (recv->zdekodowana klatka): sr {statistics.mean(pipes):.2f}, med {pct(pipes, 50):.2f}, "
            f"p95 {pct(pipes, 95):.2f}, max {max(pipes):.2f} ms")
        if shows:
            log(f"Pipeline z podgladem (recv->wyswietlenie): sr {statistics.mean(shows):.2f}, "
                f"med {pct(shows, 50):.2f}, p95 {pct(shows, 95):.2f}, max {max(shows):.2f} ms")

    if torch_results:
        log("--- Test latarki (latarka->zdekodowana klatka w PC) ---")
        for r in torch_results:
            def f(v):
                return f"{v:.0f} ms" if v is not None else "brak"
            log(f"  cykl {r['cycle']}: ON pierwsza={f(r['on_low_ms'])} (od konca API {f(r['on_low_ms_after_api'])}) "
                f"| ON polowa={f(r['on_half_ms'])} | OFF pierwsza={f(r['off_change_ms'])} "
                f"(od konca API {f(r['off_change_ms_after_api'])}) | OFF powrot={f(r['off_back_ms'])}")
        lows = [r["on_low_ms"] for r in torch_results if r["on_low_ms"] is not None]
        if lows:
            log(f"  SREDNIO ON pierwsza zmiana: {statistics.mean(lows):.0f} ms (min {min(lows):.0f}, max {max(lows):.0f})")
        pipes = [r["pipe_on_low_ms"] for r in torch_results if r["pipe_on_low_ms"] is not None]
        if pipes:
            log(f"  Pipeline PC w momencie zmiany: {statistics.mean(pipes):.1f} ms")
        log("  (czas mierzony od startu zapytania API do telefonu; API samo w sobie trwa ~podane ms)")

    if last_status:
        log("--- Status telefonu (ostatni) ---")
        print_phone_status(last_status, 0.0)

    log("=== KONIEC ===")


def write_csv(path: str, state: State) -> None:
    with state.lock:
        samples = list(state.samples)
    if not samples:
        log(f"CSV: brak klatek do zapisania ({path})")
        return
    cols = ["seq", "arrival", "pts", "key", "size", "dec_start", "decoded", "decode_ms", "conv_ms",
            "brightness", "shown", "shown_ms", "pipe_ms"]
    with open(path, "w", newline="", encoding="utf-8") as f:
        w = csv.writer(f)
        w.writerow(cols)
        for s in samples:
            w.writerow([
                s["seq"], f"{s['arrival']:.6f}", f"{s['pts']:.4f}", int(s["key"]), s["size"],
                f"{s['dec_start']:.6f}", f"{s['decoded']:.6f}", f"{s['decode_ms']:.3f}", f"{s['conv_ms']:.3f}",
                f"{s['brightness']:.3f}",
                f"{s['shown']:.6f}" if s["shown"] is not None else "",
                f"{s['shown_ms']:.3f}" if s["shown_ms"] is not None else "",
                f"{(s['decoded'] - s['arrival']) * 1000.0:.3f}",
            ])
    log(f"CSV: zapisano {len(samples)} klatek -> {path}")


# ----------------------------- main -----------------------------

def main() -> int:
    ap = argparse.ArgumentParser(
        description="Python CLI receiver Iriun V2 (TCP 4699) zamiast IriunWebcam.exe",
        epilog="Komendy CLI: help, status, logs [N], torch on|off|toggle, bitrate <Mb/s>, "
               "stab auto|off|standard|cinematic, latency [N], quit",
    )
    ap.add_argument("host", nargs="?", default=os.environ.get("IRIUNCAM_HOST", "192.168.0.189"))
    ap.add_argument("--port", type=int, default=4699, help="port strumienia telefonu (domyslnie 4699)")
    ap.add_argument("--api-port", type=int, default=4700, help="port API telefonu (domyslnie 4700)")
    ap.add_argument("--duration", type=float, default=0.0, help="czas dzialania w sekundach (0 = do quit/Ctrl+C)")
    ap.add_argument("--preview", action="store_true", help="okno podgladu OpenCV (domyslnie tylko CLI)")
    ap.add_argument("--scale", type=float, default=0.5, help="skala okna podgladu (domyslnie 0.5)")
    ap.add_argument("--no-api", action="store_true", help="nie odpytywac API telefonu (tylko odbior strumienia)")
    ap.add_argument("--kill-iriun", action="store_true", help="zamknij IriunWebcam.exe przed startem")
    ap.add_argument("--stats-interval", type=float, default=1.0, help="co ile sekund linia statystyk (domyslnie 1.0)")
    ap.add_argument("--test", type=int, default=0, metavar="N",
                    help="automatyczny test latarki N cykli po --warmup; bez --duration konczy po tescie")
    ap.add_argument("--warmup", type=float, default=2.0, help="sekundy rozgrzewki przed testem (domyslnie 2.0)")
    ap.add_argument("--pulse-on-ms", type=float, default=450.0, help="jak dlugo latarka ma byc wlaczona (ms)")
    ap.add_argument("--pulse-gap-ms", type=float, default=1200.0, help="przerwa po wylaczeniu latarki (ms)")
    ap.add_argument("--csv", default=None, help="zapisz metryki per klatka do CSV")
    args = ap.parse_args()

    state = State(preview=args.preview)
    state.api_enabled = not args.no_api

    log(f"Iriun V2 PC receiver (Python) -> {args.host}:{args.port} | API {args.host}:{args.api_port} "
        f"| preview={'on' if args.preview else 'off'} | API={'on' if state.api_enabled else 'off'}")
    handle_existing_iriun(args)

    recv = threading.Thread(target=receiver_thread, args=(state, args.host, args.port), daemon=True)
    dec = threading.Thread(target=decoder_thread, args=(state,), daemon=True)
    stats = threading.Thread(target=stats_loop, args=(state, args), daemon=True)
    inp = threading.Thread(target=input_loop, args=(state, args), daemon=True)
    recv.start()
    dec.start()
    stats.start()
    inp.start()

    if args.duration > 0:
        def timer():
            deadline = state.started + args.duration
            while not state.stop.wait(0.2):
                if time.perf_counter() >= deadline:
                    shutdown(state)
                    break
        threading.Thread(target=timer, daemon=True).start()

    if args.test > 0 and state.api_enabled:
        def auto_test():
            if not state.stop.wait(args.warmup):
                torch_pulse_test(state, args, args.test)
                if args.duration <= 0:
                    shutdown(state)
        threading.Thread(target=auto_test, daemon=True).start()

    try:
        if args.preview:
            preview_loop(state, args.scale)
        else:
            while not state.stop.wait(0.2):
                pass
    except KeyboardInterrupt:
        log("Ctrl+C - koncze")
    finally:
        shutdown(state)
        try:
            state.dec_q.put_nowait(None)
        except Exception:
            pass
        recv.join(timeout=1.5)
        dec.join(timeout=2.0)
        stats.join(timeout=1.0)

    print_summary(state, args)
    if args.csv:
        write_csv(args.csv, state)

    if state.conn_error and not state.raw_frames:
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
