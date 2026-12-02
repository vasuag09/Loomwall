#!/usr/bin/env python3
"""
Loomwall power benchmark: what does a live wallpaper actually cost?

Why not just look at CPU %? On Apple silicon, video is decoded by the media
engine and composited by the GPU, and neither shows up as the app's CPU time.
`top` attributes most of the cost to WindowServer, whose load swings with
everything else on screen. The only honest number is chip power, from
`powermetrics` (needs sudo):

    Combined Power (CPU + GPU + ANE), in milliwatts

Method: A/B/A. Every measured run sits between two idle baselines, and the
reported cost is the run's median minus the mean of the two baselines'
medians. Spread (p10–p90) is shown so noise is visible, not hidden.

Usage
-----
  # Loomwall with one or more videos (launches and quits it for you)
  sudo python3 scripts/benchmark.py --loomwall build/Loomwall.app a.mp4 b.mp4

  # Any other wallpaper app: you start/stop it when prompted
  sudo python3 scripts/benchmark.py --manual "Wallper"

Options: --seconds N (default 30), --warmup N (default 5), --json out.json

For valid results: plug in to power, close or hide all windows so the desktop
is visible, turn off auto-brightness, and don't touch the Mac while it runs.
Without sudo the script falls back to `top` and says so; treat those numbers
as rough.
"""
import argparse, json, os, re, statistics, subprocess, sys, time

DOMAIN = "io.github.vasuag09.loomwall"


# ---------- samplers ----------

def sample_powermetrics(seconds):
    out = subprocess.run(
        ["powermetrics", "--samplers", "cpu_power,gpu_power", "-i", "1000", "-n", str(seconds)],
        capture_output=True, text=True).stdout
    combined = [float(x) for x in re.findall(r"Combined Power \(CPU \+ GPU \+ ANE\):\s*([\d.]+)\s*mW", out)]
    gpu = [float(x) for x in re.findall(r"GPU Power:\s*([\d.]+)\s*mW", out)]
    return {"power_mW": combined, "gpu_mW": gpu}


def sample_top(seconds):
    out = subprocess.run(["top", "-l", str(seconds + 1), "-s", "1", "-n", "500",
                          "-stats", "pid,cpu,power,command"], capture_output=True, text=True).stdout
    chain = ("WindowServer", "VTDecoderXPCService", "Loomwall")
    cpu, energy = [], []
    for block in out.split("Processes:")[2:]:
        c = e = 0.0
        for line in block.splitlines():
            m = re.match(r"\s*\d+\s+([\d.]+)\s+([\d.]+)\s+(.+?)\s*$", line)
            if m and m.group(3) in chain:
                c += float(m.group(1)); e += float(m.group(2))
        cpu.append(c); energy.append(e)
    return {"cpu_pct": cpu, "energy_impact": energy}


def stats(values):
    if not values:
        return None
    v = sorted(values)
    pick = lambda q: v[min(len(v) - 1, int(q * (len(v) - 1)))]
    return {"median": round(statistics.median(v), 1), "p10": round(pick(0.1), 1),
            "p90": round(pick(0.9), 1), "n": len(v)}


# ---------- helpers ----------

def probe(path):
    try:
        out = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
                              "stream=codec_name,width,height,avg_frame_rate", "-of", "csv=p=0", path],
                             capture_output=True, text=True).stdout.strip()
        codec, w, h, fps = out.split(",")
        num, den = fps.split("/")
        return f"{w}x{h} {codec.upper()} {round(int(num) / int(den))}fps"
    except Exception:
        return os.path.basename(path)


def quit_loomwall():
    subprocess.run(["pkill", "-x", "Loomwall"], capture_output=True)
    for _ in range(50):
        if subprocess.run(["pgrep", "-x", "Loomwall"], capture_output=True).returncode != 0:
            return
        time.sleep(0.1)


def as_user(cmd):
    """Under sudo, run the app as the real user so it uses their session and defaults."""
    user = os.environ.get("SUDO_USER")
    return ["sudo", "-u", user] + cmd if user and os.geteuid() == 0 else cmd


# ---------- main ----------

def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--loomwall", metavar="APP", help="path to Loomwall.app")
    ap.add_argument("--manual", metavar="NAME", help="benchmark another app; you start/stop it when prompted")
    ap.add_argument("videos", nargs="*")
    ap.add_argument("--seconds", type=int, default=30)
    ap.add_argument("--warmup", type=int, default=5)
    ap.add_argument("--json", metavar="FILE")
    ap.add_argument("--markdown", metavar="FILE", help="also write a results table")
    args = ap.parse_args()
    if not (args.manual or (args.loomwall and args.videos)):
        ap.print_help(); sys.exit(2)

    precise = os.geteuid() == 0
    sample = sample_powermetrics if precise else sample_top
    metric = "power_mW" if precise else "energy_impact"
    unit = "mW" if precise else "energy impact (rough)"
    if not precise:
        print("WARNING: not running as root, so falling back to `top`. These numbers are rough;")
        print("         run with sudo for chip power in milliwatts.\n")
    if "Battery Power" in subprocess.run(["pmset", "-g", "batt"], capture_output=True, text=True).stdout:
        print("WARNING: on battery. Plug in for stable, publishable numbers.\n")

    def baseline(label):
        print(f"  baseline ({label}) {args.seconds}s…", flush=True)
        return sample(args.seconds)

    results = {"method": "powermetrics" if precise else "top", "unit": unit,
               "seconds": args.seconds, "runs": []}

    def record(label, before, during, after):
        b = [stats(before[metric]), stats(after[metric])]
        d = stats(during[metric])
        base = statistics.mean(x["median"] for x in b if x)
        cost = round(d["median"] - base, 1)
        noise = round(max(abs(b[0]["median"] - b[1]["median"]), 0.1), 1)
        verdict = "real" if abs(cost) > 2 * noise else "within noise"
        print(f"  → {label}: {d['median']} {unit} (p10–p90 {d['p10']}–{d['p90']}), "
              f"idle {round(base, 1)}, cost {cost:+} ± {noise}  [{verdict}]\n")
        results["runs"].append({"label": label, "during": d, "baselines": b,
                                "cost": cost, "noise": noise, "verdict": verdict})

    saved = "/tmp/loomwall-bench-defaults.plist"
    had_prefs = False

    try:
        if args.manual:
            before = baseline("before")
            input(f"\nStart {args.manual} with a wallpaper playing, show the desktop, then press Return…")
            time.sleep(args.warmup)
            print(f"  measuring {args.manual} {args.seconds}s…", flush=True)
            during = sample(args.seconds)
            input(f"\nQuit {args.manual}, then press Return…")
            after = baseline("after")
            record(args.manual, before, during, after)
        else:
            binary = os.path.join(args.loomwall, "Contents/MacOS/Loomwall")
            had_prefs = subprocess.run(as_user(["defaults", "export", DOMAIN, saved]),
                                       capture_output=True).returncode == 0
            quit_loomwall()
            prev = baseline("start")
            for video in args.videos:
                label = f"Loomwall · {probe(video)}"
                print(f"{label}", flush=True)
                proc = subprocess.Popen(as_user([binary, os.path.abspath(video),
                                                 "-pauseOnBattery", "NO", "-pauseWhenCovered", "NO",
                                                 "-matchDesktopPicture", "NO"]),
                                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                time.sleep(args.warmup)
                print(f"  playing {args.seconds}s…", flush=True)
                during = sample(args.seconds)
                proc.terminate(); proc.wait(timeout=10); quit_loomwall()
                time.sleep(2)
                after = baseline("after")
                record(label, prev, during, after)
                prev = after
    finally:
        if args.loomwall:
            # Put the user's own settings back so the test video isn't left as their wallpaper.
            if had_prefs:
                subprocess.run(as_user(["defaults", "import", DOMAIN, saved]), capture_output=True)
            else:
                subprocess.run(as_user(["defaults", "delete", DOMAIN]), capture_output=True)
            print("(Loomwall was quit for the test; reopen it to get your wallpaper back.)")

    if args.json:
        with open(args.json, "w") as f:
            json.dump(results, f, indent=2)
        print(f"wrote {args.json}")
    if args.markdown:
        machine = subprocess.run(["sysctl", "-n", "machdep.cpu.brand_string"], capture_output=True, text=True).stdout.strip()
        osver = subprocess.run(["sw_vers", "-productVersion"], capture_output=True, text=True).stdout.strip()
        lines = [f"Measured {time.strftime('%Y-%m-%d')} on {machine}, macOS {osver}, "
                 f"{results['method']} ({unit}), {args.seconds}s per run, A/B/A baselines.", "",
                 f"| Run | Median | p10–p90 | Idle | Cost | |", "|---|---|---|---|---|---|"]
        for r in results["runs"]:
            d = r["during"]
            idle = round(statistics.mean(b["median"] for b in r["baselines"]), 1)
            lines.append(f"| {r['label']} | {d['median']} | {d['p10']}–{d['p90']} | {idle} | "
                         f"{r['cost']:+} ± {r['noise']} | {r['verdict']} |")
        with open(args.markdown, "w") as f:
            f.write("\n".join(lines) + "\n")
        print(f"wrote {args.markdown}")


if __name__ == "__main__":
    main()
