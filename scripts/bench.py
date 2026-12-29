#!/usr/bin/env python3
"""Iriun V2 - tester API + benchmark strumienia.

Sprawdza:
  1) API HTTP na porcie 4700 (GET /health, GET /status)
  2) Strumien Iriun na porcie 4699: format, FPS, bitrate, keyframe, gapy, jitter
  3) Dekodowanie HEVC przez ffmpeg (jesli dostepny) + opcjonalny snapshot
  4) Strona PC (Windows): reconnecty TCP IriunWebcam.exe i jego CPU

Przyklad:
  python scripts/bench.py 192.168.0.189
  python scripts/bench.py 192.168.0.189 -d 15 --snapshot podglad.png
  python scripts/bench.py 192.168.0.189 --save-hevc stream.hevc --no-pc
"""
import argparse
import ctypes
import ctypes.wintypes as wt
import glob
import json
import os
import shutil
import socket
import statistics
import struct
import subprocess
import sys
import tempfile
import time
import urllib.request

try:
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
except Exception:
    pass


# ----------------------------- API HTTP -----------------------------

def api_get(host, port, path, timeout=2.0):
    url = f"http://{host}:{port}{path}"
    with urllib.request.urlopen(url, timeout=timeout) as r:
        raw = r.read().decode("utf-8", "replace")
        return r.status, json.loads(raw)


def test_api(host, port):
    print(f"\n=== API http://{host}:{port} ===")
    result = {"ok": False}
    try:
        st, health = api_get(host, port, "/health")
        print(f"/health -> {st} {json.dumps(health, ensure_ascii=True)}")
        st, status = api_get(host, port, "/status")
        print(f"/status -> {st}")
        print(json.dumps(status, indent=2, ensure_ascii=True))
        result = status
        if status.get("streaming"):
            print("API: OK, strumien dziala")
        else:
            print("API: odpowiada, ale strumien nie jest uruchomiony")
    except Exception as e:
        print(f"API niedostepne: {e}")
    return result


# ----------------------------- Strumien 4699 -----------------------------

def nal_types(data):
    types = []
    i = 0
    n = len(data)
    while i + 4 < n:
        if data[i:i + 4] == b"\x00\x00\x00\x01":
            types.append((data[i + 4] >> 1) & 0x3F)
            i += 4
        elif data[i:i + 3] == b"\x00\x00\x01":
            types.append((data[i + 3] >> 1) & 0x3F)
            i += 3
        else:
            i += 1
    return types


def read_exact(sock, n, deadline):
    buf = b""
    while len(buf) < n:
        remain = deadline - time.monotonic()
        if remain <= 0:
            raise TimeoutError()
        sock.settimeout(min(remain, 0.5))
        try:
            chunk = sock.recv(n - len(buf))
        except socket.timeout:
            continue
        if not chunk:
            raise ConnectionError("peer closed")
        buf += chunk
    return buf


def pkt(typ):
    return bytes([4, 0, 0, typ])


def capture_stream(host, port, duration, hevc_path=None, pc_pid=None):
    s = socket.create_connection((host, port), timeout=3)
    s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    s.sendall(pkt(0x04))
    s.sendall(pkt(0x0B))

    tmp = None
    if hevc_path is None:
        tmp = tempfile.NamedTemporaryFile(delete=False, suffix=".hevc")
        out_path = tmp.name
        tmp.close()
    else:
        out_path = hevc_path
    out = open(out_path, "wb")

    fmt = None
    frames = []          # (arrival_time, size, is_key, pts)
    key_times = []
    start = time.monotonic()
    end = start + duration
    last_poll = 0.0
    pc_ports = set()
    pc_cpu_0 = proc_cpu_seconds(pc_pid) if (pc_pid and os.name == "nt") else None
    pc_wall_0 = time.monotonic()
    pc_reconnect_samples = []

    try:
        while time.monotonic() < end:
            now = time.monotonic()
            if os.name == "nt" and pc_pid and now - last_poll >= 0.2:
                last_poll = now
                try:
                    for p in tcp_local_ports(port, pc_pid):
                        pc_ports.add(p)
                except Exception:
                    pass
            try:
                head = read_exact(s, 4, end)
            except TimeoutError:
                break
            length = head[0] | (head[1] << 8) | (head[2] << 16)
            typ = head[3]
            if length < 4 or length > 16 * 1024 * 1024:
                print(f"Nieprawidlowa dlugosc pakietu: {length} typ=0x{typ:02X}")
                break
            payload = read_exact(s, length - 4, end) if length > 4 else b""
            now = time.monotonic()
            if typ == 0x0A and len(payload) >= 20:
                ver, flags, w, h, fps_bits = struct.unpack_from("<IIIII", payload, 0)
                fps = struct.unpack("<f", struct.pack("<I", fps_bits))[0]
                fmt = {"width": w, "height": h, "fps": fps, "version": hex(ver), "flags": flags}
            elif typ == 0x08 and len(payload) >= 4:
                pts = struct.unpack_from("<f", payload, 0)[0]
                data = payload[4:]
                nals = nal_types(data)
                is_key = any(t in (16, 21, 32, 33, 34) for t in nals)
                frames.append((now, len(data), is_key, pts))
                if is_key:
                    key_times.append(now)
                out.write(data)
    except ConnectionError as e:
        print(f"Polaczenie zamkniete: {e}")
    finally:
        out.close()
        try:
            s.close()
        except Exception:
            pass
        if tmp is not None and hevc_path is None:
            tmp_path = out_path
        else:
            tmp_path = out_path

    pc_cpu_1 = proc_cpu_seconds(pc_pid) if (pc_pid and os.name == "nt") else None
    pc_wall_1 = time.monotonic()
    pc_cpu_pct = None
    if pc_cpu_0 is not None and pc_cpu_1 is not None and pc_wall_1 > pc_wall_0:
        pc_cpu_pct = (pc_cpu_1 - pc_cpu_0) / (pc_wall_1 - pc_wall_0) * 100.0

    return {
        "format": fmt,
        "frames": frames,
        "key_times": key_times,
        "path": tmp_path,
        "temp": hevc_path is None,
        "pc_ports": pc_ports,
        "pc_cpu_pct": pc_cpu_pct,
        "pc_wall": pc_wall_1 - pc_wall_0,
    }


def analyze(cap):
    frames = cap["frames"]
    key_times = cap["key_times"]
    if not frames:
        return None
    t0 = frames[0][0]
    t1 = frames[-1][0]
    span = max(t1 - t0, 1e-6)
    n = len(frames)
    sizes = [f[1] for f in frames]
    times = [f[0] for f in frames]
    gaps = [times[i + 1] - times[i] for i in range(n - 1)]
    keys = sum(1 for f in frames if f[2])
    key_intervals = [(key_times[i + 1] - key_times[i]) for i in range(len(key_times) - 1)]
    total_bytes = sum(sizes)
    stats = {
        "frames": n,
        "duration": span,
        "fps_avg": (n - 1) / span if n > 1 else 0.0,
        "mbps_avg": total_bytes * 8 / span / 1_000_000 if span > 0 else 0.0,
        "keyframes": keys,
        "key_interval_avg": statistics.mean(key_intervals) if key_intervals else 0.0,
        "frame_kb_avg": statistics.mean(sizes) / 1024,
        "frame_kb_min": min(sizes) / 1024,
        "frame_kb_max": max(sizes) / 1024,
        "gap_ms_avg": statistics.mean(gaps) * 1000 if gaps else 0.0,
        "gap_ms_p95": sorted(gaps)[int(len(gaps) * 0.95)] * 1000 if gaps else 0.0,
        "gap_ms_max": max(gaps) * 1000 if gaps else 0.0,
        "gaps_over_100ms": sum(1 for g in gaps if g > 0.1),
        "gaps_over_200ms": sum(1 for g in gaps if g > 0.2),
    }
    return stats


# ----------------------------- ffmpeg -----------------------------

def find_ffmpeg():
    exe = shutil.which("ffmpeg")
    if exe:
        return exe
    if os.name == "nt":
        cands = glob.glob(os.path.join(os.environ.get("LOCALAPPDATA", ""),
                                       "Microsoft", "WinGet", "Packages", "*FFmpeg*", "**", "ffmpeg.exe"),
                          recursive=True)
        if cands:
            return cands[0]
        for p in (r"C:\ffmpeg\bin\ffmpeg.exe",):
            if os.path.isfile(p):
                return p
    return None


def decode_check(path, ffmpeg, snapshot=None):
    if not ffmpeg or not os.path.isfile(path) or os.path.getsize(path) == 0:
        return {"available": False}
    p = subprocess.run([ffmpeg, "-hide_banner", "-nostats", "-f", "hevc", "-i", path, "-f", "null", "-"],
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=120)
    err = p.stderr.decode("utf-8", "replace")
    decoded = 0
    for line in err.splitlines():
        if "frame=" in line:
            try:
                decoded = int(line.split("frame=")[1].strip().split()[0])
            except Exception:
                pass
    errors = [ln for ln in err.splitlines() if ("Error" in ln or "Invalid" in ln or "error" in ln.lower()) and "frame=" not in ln]
    res = {"available": True, "returncode": p.returncode, "decoded_frames": decoded, "error_lines": len(errors)}
    if snapshot:
        ext = os.path.splitext(snapshot)[1].lower()
        if ext not in (".png", ".jpg", ".jpeg"):
            snapshot += ".png"
        sp = subprocess.run([ffmpeg, "-y", "-hide_banner", "-loglevel", "error", "-f", "hevc", "-i", path,
                             "-frames:v", "1", snapshot],
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=60)
        res["snapshot"] = snapshot if sp.returncode == 0 else f"blad: {sp.stderr.decode('utf-8','replace')[:120]}"
    return res


# ----------------------------- PC side (Windows) -----------------------------

if os.name == "nt":
    _iphlpapi = ctypes.windll.iphlpapi
    _k32 = ctypes.windll.kernel32
    _k32.OpenProcess.restype = wt.HANDLE
    _k32.OpenProcess.argtypes = [wt.DWORD, wt.BOOL, wt.DWORD]
    _k32.CloseHandle.argtypes = [wt.HANDLE]
    _k32.GetProcessTimes.argtypes = [wt.HANDLE, ctypes.POINTER(wt.FILETIME), ctypes.POINTER(wt.FILETIME),
                                     ctypes.POINTER(wt.FILETIME), ctypes.POINTER(wt.FILETIME)]
    _k32.GetProcessTimes.restype = wt.BOOL

    class _R4(ctypes.Structure):
        _fields_ = [("dwState", wt.DWORD), ("dwLocalAddr", wt.DWORD), ("dwLocalPort", wt.DWORD),
                    ("dwRemoteAddr", wt.DWORD), ("dwRemotePort", wt.DWORD), ("dwOwningPid", wt.DWORD)]

    class _R6(ctypes.Structure):
        _fields_ = [("ucLocalAddr", ctypes.c_ubyte * 16), ("dwLocalScopeId", wt.DWORD), ("dwLocalPort", wt.DWORD),
                    ("ucRemoteAddr", ctypes.c_ubyte * 16), ("dwRemoteScopeId", wt.DWORD), ("dwRemotePort", wt.DWORD),
                    ("dwState", wt.DWORD), ("dwOwningPid", wt.DWORD)]

    def _tcp_rows(family, cls):
        size = wt.DWORD(0)
        _iphlpapi.GetExtendedTcpTable(None, ctypes.byref(size), False, family, 5, 0)
        buf = ctypes.create_string_buffer(size.value)
        rc = _iphlpapi.GetExtendedTcpTable(buf, ctypes.byref(size), False, family, 5, 0)
        if rc != 0:
            return []
        n = ctypes.c_uint32.from_buffer(buf).value
        sz = ctypes.sizeof(cls)
        rows = []
        off = 4
        for _ in range(n):
            r = cls.from_buffer_copy(buf.raw[off:off + sz])
            off += sz
            lport = socket.ntohs(r.dwLocalPort & 0xffff)
            rport = socket.ntohs(r.dwRemotePort & 0xffff)
            rows.append((r.dwState, lport, rport, r.dwOwningPid))
        return rows

    def tcp_local_ports(remote_port, pid=None):
        res = set()
        for st, lp, rp, owner in _tcp_rows(2, _R4) + _tcp_rows(23, _R6):
            if rp == remote_port and st != 10 and (pid is None or owner == pid):
                res.add(lp)
        return res

    def find_pid(name):
        try:
            out = subprocess.check_output(["tasklist", "/FI", f"IMAGENAME eq {name}", "/FO", "CSV", "/NH"],
                                          stderr=subprocess.DEVNULL, timeout=5).decode("utf-8", "replace")
            for line in out.splitlines():
                parts = [x.strip('"') for x in line.split('","')]
                if len(parts) >= 2 and parts[0].lower() == name.lower():
                    return int(parts[1])
        except Exception:
            pass
        return None

    def proc_cpu_seconds(pid):
        if not pid:
            return None
        h = _k32.OpenProcess(0x1000, False, pid)
        if not h:
            return None
        try:
            c, e, k, u = wt.FILETIME(), wt.FILETIME(), wt.FILETIME(), wt.FILETIME()
            if not _k32.GetProcessTimes(h, ctypes.byref(c), ctypes.byref(e), ctypes.byref(k), ctypes.byref(u)):
                return None
            kt = (k.dwHighDateTime << 32) | k.dwLowDateTime
            ut = (u.dwHighDateTime << 32) | u.dwLowDateTime
            return (kt + ut) / 1e7
        finally:
            _k32.CloseHandle(h)
else:
    def tcp_local_ports(remote_port, pid=None):
        return set()

    def find_pid(name):
        return None


# ----------------------------- main -----------------------------

def main():
    ap = argparse.ArgumentParser(description="Iriun V2 API tester + stream benchmark")
    ap.add_argument("host", nargs="?", default=os.environ.get("IRIUNCAM_HOST", "192.168.0.189"))
    ap.add_argument("-d", "--duration", type=float, default=10.0)
    ap.add_argument("--api-port", type=int, default=4700)
    ap.add_argument("--stream-port", type=int, default=4699)
    ap.add_argument("--snapshot", default=None, help="zapisz pierwsza klatke jako PNG/JPG")
    ap.add_argument("--save-hevc", default=None, help="zapisz przechwycony strumien HEVC")
    ap.add_argument("--no-api", action="store_true")
    ap.add_argument("--no-stream", action="store_true")
    ap.add_argument("--no-pc", action="store_true")
    args = ap.parse_args()

    print(f"Host: {args.host}  czas: {args.duration:g}s")
    api_status = {} if args.no_api else test_api(args.host, args.api_port)

    pc_pid = None
    if not args.no_pc and os.name == "nt":
        pc_pid = find_pid("IriunWebcam.exe")
        print(f"\nIriunWebcam.exe PID: {pc_pid if pc_pid else 'nie znaleziono'}")

    cap = None
    stats = None
    dec = {"available": False}
    if not args.no_stream:
        print(f"\n=== Strumien {args.host}:{args.stream_port} ({args.duration:g}s) ===")
        try:
            cap = capture_stream(args.host, args.stream_port, args.duration, args.save_hevc, pc_pid)
            fmt = cap["format"]
            if fmt:
                print(f"Format: {fmt['width']}x{fmt['height']} @ {fmt['fps']:g} fps")
            stats = analyze(cap)
            ffmpeg = find_ffmpeg()
            dec = decode_check(cap["path"], ffmpeg, args.snapshot)
            if stats is None:
                print("Brak klatek wideo!")
            else:
                print(f"Klatki: {stats['frames']}  czas: {stats['duration']:.2f}s")
                print(f"FPS: {stats['fps_avg']:.2f}  Bitrate: {stats['mbps_avg']:.2f} Mb/s  Keyframe: {stats['keyframes']} (co ~{stats['key_interval_avg']:.2f}s)")
                print(f"Rozmiar klatki: avg {stats['frame_kb_avg']:.1f} kB  min {stats['frame_kb_min']:.1f}  max {stats['frame_kb_max']:.1f}")
                print(f"Odstepy: avg {stats['gap_ms_avg']:.1f} ms  p95 {stats['gap_ms_p95']:.1f} ms  max {stats['gap_ms_max']:.1f} ms")
                print(f"Zaciny: >100ms: {stats['gaps_over_100ms']}  >200ms: {stats['gaps_over_200ms']}")
            if dec.get("available"):
                print(f"FFmpeg: zdekodowano {dec.get('decoded_frames')} klatek, bledy: {dec.get('error_lines')}, rc={dec.get('returncode')}")
                if dec.get("snapshot"):
                    print(f"Snapshot: {dec['snapshot']}")
            else:
                print("FFmpeg: niedostepny (pominieto walidacje dekodowania)")
            if pc_pid:
                reconnects = max(0, len(cap["pc_ports"]) - 1)
                print(f"PC IriunWebcam: porty TCP do telefonu: {len(cap['pc_ports'])} (reconnecty: {reconnects})")
                if cap["pc_cpu_pct"] is not None:
                    print(f"PC IriunWebcam CPU: {cap['pc_cpu_pct']:.1f}% jednego rdzenia")
        except Exception as e:
            print(f"Blad przechwytywania: {e}")
        finally:
            if cap and cap.get("temp"):
                try:
                    os.unlink(cap["path"])
                except Exception:
                    pass

    # ----------------------------- verdict -----------------------------
    print("\n=== PODSUMOWANIE ===")
    if api_status:
        st = api_status
        br = st.get("bitrate", {}) if isinstance(st, dict) else {}
        print(f"API: ok={st.get('ok')} streaming={st.get('streaming')} hw={st.get('encoderHardware')} "
              f"bitrate={br.get('currentMbps')} / limit {br.get('limitMbps')} Mb/s")
        mt = st.get("metrics") or {}
        if mt:
            print("API metryki: FPS {:.1f}/{} (kamera {:.1f}) | latencja {:.0f} ms (zapis {:.1f} ms, baza {:.1f} ms) | "
                  "siec {:.1f} Mb/s | CPU {:.0f}% | RAM {:.0f}/{:.0f} MB | termika {}".format(
                      mt.get("fpsEncoded", 0), mt.get("targetFps", 0), mt.get("fpsCamera", 0),
                      mt.get("latencyMs", 0), mt.get("writeMs", 0), mt.get("baselineMs", 0),
                      mt.get("mbps", 0), mt.get("cpuPct", 0), mt.get("ramUsedMB", 0), mt.get("ramTotalMB", 0),
                      mt.get("thermal", "?")))
    if stats:
        target = cap["format"]["fps"] if cap and cap.get("format") else 0
        fps = stats["fps_avg"]
        if target and fps >= target * 0.9:
            print(f"FPS: OK ({fps:.1f}/{target:g})")
        else:
            print(f"FPS: WARN ({fps:.1f}/{target:g}) - mozliwe obciazenie telefonu/Wi-Fi")
        if stats["gap_ms_max"] <= 200 and stats["gaps_over_200ms"] == 0:
            print(f"PlynnoSC: OK (max gap {stats['gap_ms_max']:.0f} ms)")
        else:
            print(f"PlynnoSC: WARN (max gap {stats['gap_ms_max']:.0f} ms, >200ms: {stats['gaps_over_200ms']})")
        if dec.get("available") and dec.get("error_lines", 0) == 0 and dec.get("returncode") == 0:
            print("Dekodowanie HEVC: OK")
        elif dec.get("available"):
            print("Dekodowanie HEVC: WARN (blad ffmpeg)")
        if pc_pid and cap:
            rec = max(0, len(cap["pc_ports"]) - 1)
            print(f"Reconnecty Iriun PC: {'OK (0)' if rec == 0 else f'WARN ({rec})'}")


if __name__ == "__main__":
    main()
