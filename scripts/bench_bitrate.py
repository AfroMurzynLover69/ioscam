#!/usr/bin/env python3
"""Iriun V2 - benchmark zakresu bitrate'u (np. 1..100 Mb/s) i szukanie optimum.

Dla kazdej wartosci ustawia GET /bitrate?mbps=X, czeka na stabilizacje, probkuje
/status (FPS, realny Mb/s, latency, encodeMs, sendMs, frameKB, CPU, termika,
bledy/dropy) i robi /snapshot (rozmiar JPEG). Wyniki zapisuje do CSV + JSON.

Przyklad:
  python scripts/bench_bitrate.py 192.168.0.189
  python scripts/bench_bitrate.py 192.168.0.189 --values 1,2,3,4,5,6,8,10,12,15,20,30,40,50,60,80,100
  python scripts/bench_bitrate.py 192.168.0.189 --restore 8
"""
import argparse
import csv
import json
import os
import statistics
import sys
import time
import urllib.request

try:
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
except Exception:
    pass

DEFAULT_VALUES = [1, 2, 3, 4, 5, 6, 7, 8, 10, 12, 15, 20, 25, 30, 40, 50, 60, 80, 100]


def http_get(url, timeout=4.0):
    with urllib.request.urlopen(url, timeout=timeout) as r:
        return r.status, r.read()


def api_json(host, port, path, timeout=4.0):
    st, raw = http_get(f"http://{host}:{port}{path}", timeout)
    return st, json.loads(raw.decode("utf-8", "replace"))


def avg(xs):
    xs = [x for x in xs if x is not None]
    return sum(xs) / len(xs) if xs else 0.0


def run(host, port, values, settle, sample_sec, interval):
    results = []
    # baseline przed zmiana bitrate'u
    _, base = api_json(host, port, "/status")
    base_drops = int(base.get("encoder", {}).get("drops", 0))
    base_errors = int(base.get("encoder", {}).get("errors", 0))
    print(f"start: mode={base.get('mode', {}).get('key')} bitrate={base.get('bitrate', {}).get('runtimeMbps')} "
          f"fps={base.get('metrics', {}).get('fpsEncoded', 0):.1f} drops={base_drops} errors={base_errors}")

    for mbps in values:
        row = {"targetMbps": mbps}
        try:
            st, _ = http_get(f"http://{host}:{port}/bitrate?mbps={mbps}")
            row["http"] = st
        except Exception as e:
            row["error"] = f"bitrate: {e}"
            results.append(row)
            print(f"{mbps:>4} Mb/s  BLAD: {e}")
            continue
        time.sleep(settle)

        smp = []
        t0 = time.time()
        while time.time() - t0 < sample_sec:
            try:
                _, s = api_json(host, port, "/status")
                m = s.get("metrics", {})
                enc = s.get("encoder", {})
                b = s.get("bitrate", {})
                smp.append({
                    "fpsEnc": float(m.get("fpsEncoded", 0) or 0),
                    "fpsCam": float(m.get("fpsCamera", 0) or 0),
                    "mbps": float(m.get("mbps", 0) or 0),
                    "lat": float(m.get("latencyMs", 0) or 0),
                    "encMs": float(m.get("encodeMs", 0) or 0),
                    "encMax": float(m.get("encodeMsMax", 0) or 0),
                    "subMs": float(m.get("submitMs", 0) or 0),
                    "sendMs": float(m.get("sendMs", 0) or 0),
                    "frameKB": float(m.get("frameKB", 0) or 0),
                    "cpu": float(m.get("cpuPct", 0) or 0),
                    "thermal": m.get("thermal", "?"),
                    "drops": int(enc.get("drops", 0) or 0),
                    "errors": int(enc.get("errors", 0) or 0),
                    "runtime": float(b.get("runtimeMbps", 0) or 0),
                    "mode": s.get("mode", {}).get("key", "?"),
                })
            except Exception as e:
                row.setdefault("sampleErrors", 0)
                row["sampleErrors"] += 1
            time.sleep(interval)

        if not smp:
            row["error"] = "brak probek /status"
            results.append(row)
            print(f"{mbps:>4} Mb/s  BLAD: brak probek")
            continue

        row.update({
            "mode": smp[-1]["mode"],
            "runtime": smp[-1]["runtime"],
            "fpsEncAvg": avg([x["fpsEnc"] for x in smp]),
            "fpsEncMin": min(x["fpsEnc"] for x in smp),
            "fpsCamAvg": avg([x["fpsCam"] for x in smp]),
            "mbpsAvg": avg([x["mbps"] for x in smp]),
            "latMsAvg": avg([x["lat"] for x in smp]),
            "encMsAvg": avg([x["encMs"] for x in smp]),
            "encMsMax": max(x["encMax"] for x in smp),
            "submitMsAvg": avg([x["subMs"] for x in smp]),
            "sendMsAvg": avg([x["sendMs"] for x in smp]),
            "frameKBAvg": avg([x["frameKB"] for x in smp]),
            "cpuPctAvg": avg([x["cpu"] for x in smp]),
            "thermal": smp[-1]["thermal"],
            "dropsDelta": max(x["drops"] for x in smp) - base_drops,
            "errorsDelta": max(x["errors"] for x in smp) - base_errors,
        })
        try:
            _, jpg = http_get(f"http://{host}:{port}/snapshot", 8.0)
            row["snapshotBytes"] = len(jpg)
        except Exception:
            row["snapshotBytes"] = 0
        results.append(row)
        print(f"{mbps:>4} Mb/s -> real {row['mbpsAvg']:6.2f} Mb/s | fps {row['fpsEncAvg']:5.1f} (min {row['fpsEncMin']:4.1f}) | "
              f"lat {row['latMsAvg']:5.1f} ms | enc {row['encMsAvg']:5.2f} ms | send {row['sendMsAvg']:4.2f} ms | "
              f"frame {row['frameKBAvg']:6.1f} kB | CPU {row['cpuPctAvg']:4.1f}% | drops {row['dropsDelta']} err {row['errorsDelta']} | "
              f"jpg {row['snapshotBytes']} B | {row['thermal']}")
    return results


def main():
    ap = argparse.ArgumentParser(description="Iriun V2 - benchmark zakresu bitrate'u")
    ap.add_argument("host", nargs="?", default=os.environ.get("IRIUNCAM_HOST", "192.168.0.189"))
    ap.add_argument("--port", type=int, default=4700)
    ap.add_argument("--values", default=",".join(str(v) for v in DEFAULT_VALUES),
                    help="lista Mb/s po przecinku (domyslnie 1,2,...,100)")
    ap.add_argument("--settle", type=float, default=4.0, help="sekundy stabilizacji po zmianie")
    ap.add_argument("--sample-sec", type=float, default=4.0, help="dlugosc probkowania /status")
    ap.add_argument("--interval", type=float, default=0.5)
    ap.add_argument("--out", default=os.path.join(os.path.dirname(os.path.abspath(__file__)), "bench_bitrate"))
    ap.add_argument("--restore", type=float, default=None, help="na koncu ustaw ten bitrate (Mb/s)")
    args = ap.parse_args()

    values = [float(x) for x in args.values.split(",") if x.strip()]
    values = [int(v) if v == int(v) else v for v in values]
    print(f"Benchmark bitrate {args.host}:{args.port} | wartosci: {values}")
    res = run(args.host, args.port, values, args.settle, args.sample_sec, args.interval)

    os.makedirs(os.path.dirname(args.out), exist_ok=True)
    with open(args.out + ".json", "w", encoding="utf-8") as f:
        json.dump(res, f, indent=2, ensure_ascii=False)
    keys = ["targetMbps", "mode", "runtime", "fpsEncAvg", "fpsEncMin", "fpsCamAvg", "mbpsAvg",
            "latMsAvg", "encMsAvg", "encMsMax", "submitMsAvg", "sendMsAvg", "frameKBAvg",
            "cpuPctAvg", "thermal", "dropsDelta", "errorsDelta", "snapshotBytes", "error"]
    with open(args.out + ".csv", "w", newline="", encoding="utf-8") as f:
        w = csv.DictWriter(f, fieldnames=keys, extrasaction="ignore")
        w.writeheader()
        for r in res:
            w.writerow(r)
    print(f"\nZapisano: {args.out}.csv i {args.out}.json")

    ok = [r for r in res if not r.get("error") and r.get("targetMbps", 0) > 0]
    good = [r for r in ok if r.get("fpsEncAvg", 0) >= 0.95 * 60 and r.get("dropsDelta", 0) == 0 and r.get("errorsDelta", 0) == 0]
    print("\n=== PODSUMOWANIE ===")
    if good:
        best = max(good, key=lambda r: r["targetMbps"])
        print(f"Pelne 60 fps bez dropow/bledow do: {best['targetMbps']} Mb/s "
              f"(real {best['mbpsAvg']:.2f} Mb/s, lat {best['latMsAvg']:.1f} ms, enc {best['encMsAvg']:.2f} ms)")
        for r in good:
            print(f"  OK  {r['targetMbps']:>4} Mb/s | real {r['mbpsAvg']:6.2f} | fps {r['fpsEncAvg']:5.1f} | lat {r['latMsAvg']:5.1f} | "
                  f"enc {r['encMsAvg']:5.2f} | frame {r['frameKBAvg']:6.1f} kB | jpg {r.get('snapshotBytes', 0)} B")
        bad = [r for r in ok if r not in good]
        if bad:
            print("Poza optimum (spadek FPS / dropy / bledy):")
            for r in bad:
                print(f"  !!  {r['targetMbps']:>4} Mb/s | real {r['mbpsAvg']:6.2f} | fps {r['fpsEncAvg']:5.1f} (min {r['fpsEncMin']:4.1f}) | "
                      f"lat {r['latMsAvg']:5.1f} | enc {r['encMsAvg']:5.2f} | drops {r['dropsDelta']} err {r['errorsDelta']}")
    else:
        print("Brak zakresu z pelnym 60 fps bez dropow/bledow.")

    if args.restore is not None:
        try:
            http_get(f"http://{args.host}:{args.port}/bitrate?mbps={args.restore}")
            print(f"Przywrocono bitrate: {args.restore} Mb/s")
        except Exception as e:
            print(f"Nie udalo sie przywrocic bitrate: {e}")


if __name__ == "__main__":
    main()
