#!/usr/bin/env python3
"""Pomiar rzeczywistego opoznienia Iriun Webcam (szklo->szklo).

Wlacza/wylacza latarke telefonu przez API (GET /torch?on=1|0) i mierzy,
po ilu ms zmienia sie jasnosc podgladu w oknie IriunWebcam na PC.

Wymaga: IriunWebcam uruchomiony z podgladem telefonu + telefon z API /torch.
Uzycie: python scripts/latency_test.py 192.168.0.189 [proby]
"""
import ctypes
import ctypes.wintypes as wt
import json
import subprocess
import sys
import time
import urllib.request

user32 = ctypes.windll.user32
gdi32 = ctypes.windll.gdi32

SRCCOPY = 0x00CC0020
CAPTUREBLT = 0x40000000


class BITMAPINFOHEADER(ctypes.Structure):
    _fields_ = [
        ("biSize", wt.DWORD), ("biWidth", wt.LONG), ("biHeight", wt.LONG),
        ("biPlanes", wt.WORD), ("biBitCount", wt.WORD), ("biCompression", wt.DWORD),
        ("biSizeImage", wt.DWORD), ("biXPelsPerMeter", wt.LONG), ("biYPelsPerMeter", wt.LONG),
        ("biClrUsed", wt.DWORD), ("biClrImportant", wt.DWORD),
    ]


class BITMAPINFO(ctypes.Structure):
    _fields_ = [("bmiHeader", BITMAPINFOHEADER), ("bmiColors", wt.DWORD * 3)]


def find_pid(name):
    out = subprocess.check_output(["tasklist", "/FI", f"IMAGENAME eq {name}", "/FO", "CSV", "/NH"]).decode("utf-8", "replace")
    for line in out.splitlines():
        parts = [x.strip('"') for x in line.split('","')]
        if len(parts) >= 2 and parts[0].lower() == name.lower():
            return int(parts[1])
    return None


def find_window(pid):
    best = None

    @ctypes.WINFUNCTYPE(ctypes.c_bool, wt.HWND, wt.LPARAM)
    def cb(hwnd, lparam):
        nonlocal best
        if not user32.IsWindowVisible(hwnd):
            return True
        p = wt.DWORD()
        user32.GetWindowThreadProcessId(hwnd, ctypes.byref(p))
        if p.value != pid:
            return True
        r = wt.RECT()
        if not user32.GetWindowRect(hwnd, ctypes.byref(r)):
            return True
        w, h = r.right - r.left, r.bottom - r.top
        if w < 200 or h < 150:
            return True
        if best is None or w * h > best[2] * best[3]:
            best = (r.left, r.top, w, h)
        return True

    user32.EnumWindows(cb, 0)
    return best


def grab_brightness(rect):
    x, y, w, h = rect
    # wnetrze podgladu (bez ramki/tytulu)
    mx, my = max(10, w // 12), max(40, h // 5)
    cw, ch = max(8, w - 2 * mx), max(8, h - my - 12)
    hdc = user32.GetDC(0)
    mem = gdi32.CreateCompatibleDC(hdc)
    bmp = gdi32.CreateCompatibleBitmap(hdc, cw, ch)
    gdi32.SelectObject(mem, bmp)
    gdi32.BitBlt(mem, 0, 0, cw, ch, hdc, x + mx, y + my, SRCCOPY | CAPTUREBLT)
    bi = BITMAPINFO()
    bi.bmiHeader.biSize = ctypes.sizeof(BITMAPINFOHEADER)
    bi.bmiHeader.biWidth = cw
    bi.bmiHeader.biHeight = -ch
    bi.bmiHeader.biPlanes = 1
    bi.bmiHeader.biBitCount = 32
    buf = ctypes.create_string_buffer(cw * ch * 4)
    gdi32.GetDIBits(mem, bmp, 0, ch, buf, ctypes.byref(bi), 0)
    gdi32.DeleteObject(bmp)
    gdi32.DeleteDC(mem)
    user32.ReleaseDC(0, hdc)
    data = buf.raw
    total = 0
    n = 0
    step = 16 * 4
    for i in range(0, len(data) - 4, step):
        b, g, r = data[i], data[i + 1], data[i + 2]
        total += (r * 3 + g * 6 + b) // 10
        n += 1
    return total / max(n, 1)


def api(host, path, timeout=2.0):
    url = f"http://{host}:4700{path}"
    with urllib.request.urlopen(url, timeout=timeout) as r:
        return json.loads(r.read().decode("utf-8", "replace"))


def torch(host, on):
    t = time.perf_counter()
    api(host, f"/torch?on={'1' if on else '0'}")
    return t


def measure_transition(host, rect, turn_on, timeout=3.0):
    base = grab_brightness(rect)
    t0 = torch(host, turn_on)
    seen = None
    samples = []
    while time.perf_counter() - t0 < timeout:
        b = grab_brightness(rect)
        samples.append(b)
        if turn_on:
            changed = b > base + 8
        else:
            changed = b < base - 8
        if changed:
            seen = time.perf_counter()
            break
    if seen is None:
        return None, base, samples[-5:]
    return (seen - t0) * 1000.0, base, samples[-5:]


def main():
    host = sys.argv[1] if len(sys.argv) > 1 else "192.168.0.189"
    tries = int(sys.argv[2]) if len(sys.argv) > 2 else 3
    pid = find_pid("IriunWebcam.exe")
    if not pid:
        print("Brak procesu IriunWebcam.exe")
        return 1
    rect = find_window(pid)
    if not rect:
        print("Nie znaleziono okna IriunWebcam")
        return 1
    print(f"IriunWebcam pid={pid} okno={rect}")
    try:
        st = api(host, "/status")
        m = st.get("metrics", {})
        print(f"Telefon: {st.get('mode', {}).get('key')} fps={m.get('fpsEncoded', 0):.1f} "
              f"latApp={m.get('latencyMs', 0):.1f}ms mbps={m.get('mbps', 0):.1f}")
    except Exception as e:
        print(f"API telefonu blad: {e}")
        return 1
    results = []
    # najpierw upewnij sie, ze latarka jest off
    try:
        api(host, "/torch?on=0")
    except Exception:
        pass
    time.sleep(0.8)
    for i in range(tries):
        ms_on, base, tail = measure_transition(host, rect, True)
        print(f"  proba {i+1}: ON  -> {('%.0f ms' % ms_on) if ms_on is not None else 'brak zmiany'} (baza {base:.1f}, koncowka {['%.1f' % x for x in tail]})")
        if ms_on is not None:
            results.append(ms_on)
        time.sleep(0.8)
        ms_off, base2, tail2 = measure_transition(host, rect, False)
        print(f"  proba {i+1}: OFF -> {('%.0f ms' % ms_off) if ms_off is not None else 'brak zmiany'} (baza {base2:.1f}, koncowka {['%.1f' % x for x in tail2]})")
        if ms_off is not None:
            results.append(ms_off)
        time.sleep(0.8)
    if results:
        print(f"SREDNIE OPOZNIENIE IRIUN (szklo->szklo): {sum(results)/len(results):.0f} ms (min {min(results):.0f}, max {max(results):.0f})")
    else:
        print("Nie wykryto zmiany jasnosci – sprawdz, czy latarka swieci w kadr / podglad Iriun widoczny")
    return 0


if __name__ == "__main__":
    sys.exit(main())
