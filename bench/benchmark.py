#!/usr/bin/env python3
"""Quartet Buddy performance benchmark — cold start + warm steady state.

Measures the production build (`swiftc -O`):

  scenario A (idle menubar, no window):
    - cold_launch_ms : `open` -> the app's own "launched" marker in
                       ~/Library/Logs/QuartetBuddy.log
    - insert_ready_ms: `open` -> the "insert: running" marker (the AU
                       plugin load — this can take seconds under load)
    - warm_cpu_pct   : mean process CPU% over the steady-state sample
                       (taken AFTER the insert is running)
    - warm_rss_mb    : resident memory + peak over the sample window

  scenario B (control window open, meters live) — via the app's own
  QB_AUTO_OPEN / QB_AUTO_CLOSE headless debug triggers:
    - window_cpu_pct : mean process CPU% with the window visible
    - post_window_cpu_pct: idle CPU% AFTER the window actually closed
                       in-process (the benchmark waits for the AUTO-CLOSE
                       marker, then samples — not a relaunch)
    - window_rss_mb  : resident memory + peak over the sample window

Both scenarios kill/launch the repo build (`build.sh`'s standard dev
loop). Scenario B briefly shows the control window on screen (~10-15 s),
then the app is relaunched clean with the window hidden. The final
state is always the app RUNNING, window hidden.

CPU samples come from `top -pid <pid> -l N -s 1`; top's first sample of a
freshly launched process is a warmup artifact (~0.0), so the leading
near-zero sample is dropped from the mean/median — the reported numbers
are honest. The raw samples are kept in the JSON for transparency.

Provenance: the git sha is recorded WITH a dirty flag, a sha256 of the
tracked diff + every untracked file, the bundle's binary sha256, the
bundle mtime, and a newest-source-vs-bundle-mtime check (a source newer
than the binary means the benchmark measured a stale build — warn loudly).

Usage:
  python3 bench/benchmark.py [--tag baseline] [--build] [--sample-seconds 5]
                            [--warm-seconds 5] [--json PATH] [--no-window]
                            [--insert-timeout 120]
"""
import argparse, hashlib, json, os, re, signal, subprocess, sys, threading, time
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
BUNDLE = REPO / "QuartetBuddy" / "build" / "Quartet Buddy.app"
LOG = Path.home() / "Library" / "Logs" / "QuartetBuddy.log"
LAUNCH_MARKER = "=== Quartet Buddy launched ==="
INSERT_MARKER = "insert: running"
AUTO_OPEN_MARKER = "control: AUTO-OPEN debug trigger"
AUTO_CLOSE_MARKER = "control: AUTO-CLOSE debug trigger"

def marker_count(marker):
    """How many times the given marker appears in the current log.

    The log is rotated (oldest lines dropped) by the app itself, so a
    byte offset is unreliable — count occurrences instead.
    """
    try:
        with open(LOG, "rb") as f:
            return f.read().decode("utf-8", "replace").count(marker)
    except OSError:
        return 0

def app_pids():
    out = subprocess.run(["pgrep", "-f", "Quartet Buddy.app"],
                         capture_output=True, text=True).stdout.split()
    return [int(p) for p in out if p.isdigit()]

def kill_app():
    pids = app_pids()
    if not pids:
        return
    for p in pids:
        try:
            os.kill(p, signal.SIGTERM)
        except ProcessLookupError:
            pass
    for _ in range(100):
        if not app_pids():
            return
        time.sleep(0.1)
    for p in app_pids():
        try:
            os.kill(p, signal.SIGKILL)
        except ProcessLookupError:
            pass
    for _ in range(50):
        if not app_pids():
            return
        time.sleep(0.1)

def wait_for_marker(baseline_count, marker, timeout=30.0):
    start = time.monotonic()
    while time.monotonic() - start < timeout:
        if marker_count(marker) > baseline_count:
            return time.monotonic() - start
        time.sleep(0.05)
    return None

def wait_for_pid(timeout=10.0):
    start = time.monotonic()
    while time.monotonic() - start < timeout:
        pids = app_pids()
        if pids:
            return pids[0]
        time.sleep(0.1)
    return None

def cpu_samples(pid, seconds):
    proc = subprocess.run(["top", "-pid", str(pid), "-l", str(seconds), "-s", "1"],
                          capture_output=True, text=True)
    vals = []
    for line in proc.stdout.splitlines():
        tokens = line.split()
        # PID, "Quartet", "Buddy", %CPU, TIME, ...
        if len(tokens) >= 4 and tokens[0] == str(pid) and tokens[1] == "Quartet":
            try:
                vals.append(float(tokens[3]))
            except ValueError:
                pass
    return vals

def drop_warmup(samples):
    """Drop the leading near-zero sample — top's first measurement of a
    freshly launched process is a warmup artifact (~0.0)."""
    while samples and samples[0] < 0.1:
        samples = samples[1:]
    return samples

def rss_mb(pid):
    try:
        out = subprocess.run(["ps", "-p", str(pid), "-o", "rss="],
                             capture_output=True, text=True).stdout.split()
        if out:
            return int(out[0]) / 1024.0  # ps prints KiB on macOS
    except Exception:
        pass
    return None

class RssSampler(threading.Thread):
    """RSS samples taken DURING the CPU window — a flat current-only
    read hides the AU-load / window-construction spikes."""
    def __init__(self, pid, step=1.0):
        super().__init__(daemon=True)
        self.pid = pid
        self.step = step
        self.samples = []
        self._stop_event = threading.Event()
    def run(self):
        while not self._stop_event.is_set():
            r = rss_mb(self.pid)
            if r is not None:
                self.samples.append(r)
            self._stop_event.wait(self.step)
    def close(self):
        self._stop_event.set()
        self.join(timeout=3.0)

def open_app(env=None):
    e = dict(os.environ)
    if env:
        e.update(env)
    subprocess.run(["open", str(BUNDLE)], env=e, check=False)

def provenance():
    """Honest build provenance — nothing in the JSON proves the binary
    came from the working tree unless we hash both."""
    out = {"git_sha": "", "git_dirty": None, "tree_sha": "",
           "bundle_sha": "", "bundle_mtime": None,
           "newest_source_mtime": None, "stale_build": None}
    try:
        out["git_sha"] = subprocess.run(
            ["git", "rev-parse", "--short", "HEAD"], cwd=REPO,
            capture_output=True, text=True).stdout.strip()
    except Exception:
        pass
    try:
        status = subprocess.run(
            ["git", "status", "--porcelain"], cwd=REPO,
            capture_output=True, text=True).stdout
        out["git_dirty"] = bool(status.strip())
    except Exception:
        out["git_dirty"] = None
    # tree sha: tracked diff + content of every untracked file
    try:
        diff = subprocess.run(
            ["git", "diff", "HEAD"], cwd=REPO,
            capture_output=True, text=True).stdout
        untracked = subprocess.run(
            ["git", "ls-files", "--others", "--exclude-standard"], cwd=REPO,
            capture_output=True, text=True).stdout.splitlines()
        h = hashlib.sha256(diff.encode())
        for rel in sorted(set(untracked)):
            # results files are benchmark output, not source — hashing them
            # makes the tree sha unstable across runs for no reason
            if rel.startswith("bench/results/"):
                continue
            p = REPO / rel
            if p.is_file():
                h.update(rel.encode())
                h.update(p.read_bytes())
        out["tree_sha"] = h.hexdigest()[:12]
    except Exception:
        pass
    # bundle binary hash + mtime
    try:
        binary = BUNDLE / "Contents" / "MacOS" / "Quartet Buddy"
        out["bundle_sha"] = hashlib.sha256(binary.read_bytes()).hexdigest()[:12]
        out["bundle_mtime"] = time.strftime("%Y-%m-%dT%H:%M:%S",
                                            time.localtime(binary.stat().st_mtime))
    except Exception:
        pass
    # stale build: newest source newer than the binary → the benchmark
    # measured an old binary (warn loudly)
    try:
        binary = BUNDLE / "Contents" / "MacOS" / "Quartet Buddy"
        bundle_mtime = binary.stat().st_mtime
        newest = 0.0
        for p in (REPO / "QuartetBuddy" / "Sources").rglob("*.swift"):
            newest = max(newest, p.stat().st_mtime)
        out["newest_source_mtime"] = time.strftime("%Y-%m-%dT%H:%M:%S", time.localtime(newest))
        out["stale_build"] = newest > bundle_mtime
    except Exception:
        pass
    try:
        out["version"] = subprocess.run(
            ["plutil", "-extract", "CFBundleShortVersionString", "raw",
             "-o", "-", str(BUNDLE / "Contents" / "Info.plist")],
            capture_output=True, text=True).stdout.strip()
    except Exception:
        pass
    return out

def sample_cpu(pid, seconds):
    """CPU samples + concurrent RSS peak over the same window."""
    sampler = RssSampler(pid)
    sampler.start()
    raw = cpu_samples(pid, int(seconds))
    sampler.close()
    honest = drop_warmup(raw)
    result = {"samples": [round(s, 2) for s in raw]}
    if honest:
        result["mean"] = round(sum(honest) / len(honest), 3)
        ordered = sorted(honest)
        n = len(ordered)
        if n % 2 == 1:
            result["median"] = round(ordered[n // 2], 3)
        else:
            result["median"] = round((ordered[n // 2 - 1] + ordered[n // 2]) / 2, 3)
        result["honest_samples"] = [round(s, 2) for s in honest]
    if sampler.samples:
        result["rss_peak_mb"] = round(max(sampler.samples), 1)
    return result

def scenario_idle(args):
    kill_app()
    time.sleep(0.5)
    log_baseline = marker_count(LAUNCH_MARKER)
    insert_baseline = marker_count(INSERT_MARKER)
    t0 = time.monotonic()
    open_app()
    cold = wait_for_marker(log_baseline, LAUNCH_MARKER, timeout=30.0)
    cold_ms = None if cold is None else round((time.monotonic() - t0) * 1000, 1)
    # the insert starts in the background — the plugin load can take
    # seconds (or minutes under load); wait for it so the sample window
    # is measured in the steady state, not mid-load
    insert_ready = wait_for_marker(insert_baseline, INSERT_MARKER, timeout=args.insert_timeout)
    insert_ms = None if insert_ready is None else round((time.monotonic() - t0) * 1000, 1)
    pid = wait_for_pid()
    result = {"cold_launch_ms": cold_ms, "insert_ready_ms": insert_ms}
    if pid is None:
        result["warm_cpu_pct"] = None
        return result
    time.sleep(args.warm_seconds)
    s = sample_cpu(pid, args.sample_seconds)
    result["warm_cpu_pct"] = s.get("mean")
    result["warm_cpu_median"] = s.get("median")
    result["warm_cpu_samples"] = s.get("samples")
    result["warm_cpu_honest_samples"] = s.get("honest_samples")
    result["warm_rss_mb"] = rss_mb(pid)
    result["warm_rss_peak_mb"] = s.get("rss_peak_mb")
    return result

def scenario_window(args):
    kill_app()
    time.sleep(0.5)
    open_baseline = marker_count(AUTO_OPEN_MARKER)
    close_baseline = marker_count(AUTO_CLOSE_MARKER)
    insert_baseline = marker_count(INSERT_MARKER)
    # the close trigger fires AFTER the window sample so the window is
    # actually open for the whole window measurement
    close_delay = 1.5 + args.warm_seconds + args.sample_seconds + 4.0
    t0 = time.monotonic()
    open_app(env={"QB_AUTO_OPEN": "1", "QB_AUTO_CLOSE": str(close_delay)})
    wait_for_marker(open_baseline, AUTO_OPEN_MARKER, timeout=15.0)
    # wait for the insert too — the window's meters + tap run alongside it
    wait_for_marker(insert_baseline, INSERT_MARKER, timeout=args.insert_timeout)
    pid = wait_for_pid()
    result = {}
    if pid is None:
        result["window_cpu_pct"] = None
        return result
    time.sleep(args.warm_seconds)
    s = sample_cpu(pid, args.sample_seconds)
    result["window_cpu_pct"] = s.get("mean")
    result["window_cpu_median"] = s.get("median")
    result["window_cpu_samples"] = s.get("samples")
    result["window_cpu_honest_samples"] = s.get("honest_samples")
    result["window_rss_mb"] = rss_mb(pid)
    result["window_rss_peak_mb"] = s.get("rss_peak_mb")
    # ---- post-window-close check: the window actually closed in-process
    # (the benchmark waits for the AUTO-CLOSE marker, then samples idle CPU
    # in the SAME process — not a relaunch)
    close_elapsed = wait_for_marker(close_baseline, AUTO_CLOSE_MARKER, timeout=args.insert_timeout)
    if close_elapsed is not None:
        time.sleep(1.0)   # let the close settle (orderOut + visibility gate)
        s2 = sample_cpu(pid, args.sample_seconds)
        result["post_window_cpu_pct"] = s2.get("mean")
        result["post_window_cpu_median"] = s2.get("median")
        result["post_window_cpu_samples"] = s2.get("samples")
        result["post_window_cpu_honest_samples"] = s2.get("honest_samples")
    else:
        result["post_window_cpu_pct"] = None
    return result

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--tag", default="baseline")
    ap.add_argument("--build", action="store_true", help="rebuild before measuring")
    ap.add_argument("--warm-seconds", type=float, default=5.0)
    ap.add_argument("--sample-seconds", type=float, default=5.0)
    ap.add_argument("--json", default=None)
    ap.add_argument("--no-window", action="store_true",
                    help="skip the window-open scenario (no window on screen)")
    ap.add_argument("--insert-timeout", type=float, default=120.0,
                    help="seconds to wait for the insert to come up (default 120)")
    args = ap.parse_args()

    if args.build:
        print("building (production, swiftc -O)…", flush=True)
        subprocess.run(["bash", "QuartetBuddy/build.sh", "--no-launch"],
                       cwd=REPO, check=True)

    if not BUNDLE.exists():
        print(f"ERROR: bundle not found: {BUNDLE} — pass --build first", file=sys.stderr)
        sys.exit(2)

    result = {"tag": args.tag, "bundle": str(BUNDLE)}
    result.update(provenance())

    print(f"provenance: sha {result.get('git_sha')} dirty={result.get('git_dirty')} "
          f"tree={result.get('tree_sha')} bundle={result.get('bundle_sha')} "
          f"bundle_mtime={result.get('bundle_mtime')}")
    if result.get("stale_build"):
        print(f"WARNING: newest source ({result.get('newest_source_mtime')}) is NEWER than "
              f"the bundle ({result.get('bundle_mtime')}) — this measures a STALE build!")

    # ---- scenario A: idle menubar ----
    idle = scenario_idle(args)
    result.update(idle)
    print(f"cold launch: {result.get('cold_launch_ms')} ms")
    if result.get("insert_ready_ms") is not None:
        print(f"insert ready: {result['insert_ready_ms']} ms")
    if result.get("warm_cpu_pct") is not None:
        print(f"idle CPU: {result['warm_cpu_pct']}% (median {result.get('warm_cpu_median')}%)  "
              f"(samples: {result.get('warm_cpu_honest_samples')})")
    if result.get("warm_rss_mb"):
        print(f"idle RSS: {result['warm_rss_mb']:.1f} MB (peak {result.get('warm_rss_peak_mb')} MB)")

    # ---- scenario B: control window open (meters live) ----
    if not args.no_window:
        win = scenario_window(args)
        result.update(win)
        print(f"window CPU: {result.get('window_cpu_pct')}% (median {result.get('window_cpu_median')}%)  "
              f"(samples: {result.get('window_cpu_honest_samples')})")
        if result.get("window_rss_mb"):
            print(f"window RSS: {result['window_rss_mb']:.1f} MB (peak {result.get('window_rss_peak_mb')} MB)")
        if result.get("post_window_cpu_pct") is not None:
            print(f"post-window idle CPU: {result['post_window_cpu_pct']}%  "
                  f"(samples: {result.get('post_window_cpu_honest_samples')})")
        else:
            print("post-window idle CPU: (window did not close in time)")

    # ---- restore: clean app running, window hidden ----
    kill_app()
    time.sleep(0.5)
    open_app()
    restore_pid = wait_for_pid(timeout=15.0)
    result["restored"] = restore_pid is not None
    print(f"restored app running (pid {restore_pid})" if restore_pid else "WARNING: app not running after benchmark")

    out = args.json or str(REPO / "bench" / "results" / f"{args.tag}.json")
    Path(out).parent.mkdir(parents=True, exist_ok=True)
    with open(out, "w") as f:
        json.dump(result, f, indent=2)
    print(f"wrote {out}")

if __name__ == "__main__":
    main()
