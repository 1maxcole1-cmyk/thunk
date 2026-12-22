"""Scenario tests for the knock detector using synthetic ~805 Hz IMU data.

Signal model (amplitudes in g, after the sensor's own scaling):
  * gravity ~1 g mostly on z, sensor noise ~0.0025 g per axis, rare idle spikes up to 0.027 g
    (yamete measured idle high-pass p99.9 0.0128 g, max 0.0268 g)
  * chassis knock: damped ~150-260 Hz ring, tau 5-10 ms, peak 0.03-0.4 g
  * desk knock beside the laptop: weaker, lower, longer (0.02-0.08 g, tau 10-18 ms)
  * typing: 6-9 keys/s, 0.004-0.03 g, tau 3-6 ms (key events reported for suppression)
  * trackpad click: haptic 0.02-0.06 g on press and release (mouse events reported)
  * lifting/moving the laptop: slow 0.1-0.4 g swings over 300-800 ms
  * music on the speakers: continuous 0.003-0.012 g vibration with beat transients
"""
import math
import random
import sys

from detector import KnockDetector, EdgeModel

RATE = 805.0
DT = 1.0 / RATE


class Scene:
    def __init__(self, seconds, seed):
        self.n = int(seconds * RATE)
        self.rng = random.Random(seed)
        self.x = [0.0] * self.n
        self.y = [0.0] * self.n
        self.z = [0.0] * self.n
        self.key_events = []      # times of keyDown / mouse events
        self.truth = []           # (time, count) of intended knock sequences
        g = (0.012, -0.018, -0.9997)
        for i in range(self.n):
            self.x[i] = g[0] + self.rng.gauss(0, 0.0025)
            self.y[i] = g[1] + self.rng.gauss(0, 0.0025)
            self.z[i] = g[2] + self.rng.gauss(0, 0.0025)

    def idle_spikes(self, per_second=0.1, lo=0.012, hi=0.027):
        t = 0.0
        total = self.n * DT
        while True:
            t += self.rng.expovariate(per_second)
            if t >= total:
                break
            self.impulse(t, self.rng.uniform(lo, hi), freq=self.rng.uniform(150, 350), tau=0.002)

    def impulse(self, t0, amp, freq=200.0, tau=0.008, direction=None):
        if direction is None:
            # mostly vertical, some lateral
            dx, dy, dz = self.rng.gauss(0, 0.35), self.rng.gauss(0, 0.35), 1.0
            norm = math.sqrt(dx * dx + dy * dy + dz * dz)
            direction = (dx / norm, dy / norm, dz / norm)
        i0 = int(t0 * RATE)
        phase = self.rng.uniform(0, 2 * math.pi)
        length = int(tau * 8 * RATE) + 2
        for k in range(length):
            i = i0 + k
            if i >= self.n:
                break
            tt = k * DT
            v = amp * math.exp(-tt / tau) * math.sin(2 * math.pi * freq * tt + phase + math.pi / 2)
            self.x[i] += v * direction[0]
            self.y[i] += v * direction[1]
            self.z[i] += v * direction[2]

    def knock(self, t0, amp, desk=False):
        if desk:
            self.impulse(t0, amp, freq=self.rng.uniform(90, 160), tau=self.rng.uniform(0.010, 0.018))
        else:
            self.impulse(t0, amp, freq=self.rng.uniform(150, 260), tau=self.rng.uniform(0.005, 0.010))

    def sequence(self, t0, count, amp, desk=False, spacing=(0.14, 0.30)):
        t = t0
        for k in range(count):
            a = amp * self.rng.uniform(0.75, 1.25)
            self.knock(t, a, desk)
            t += self.rng.uniform(*spacing)
        self.truth.append((t0, count))

    def typing(self, t0, seconds, report_events=True, lo=0.004, hi=0.03):
        t = t0
        while t < t0 + seconds:
            amp = self.rng.uniform(lo, hi)
            self.impulse(t, amp, freq=self.rng.uniform(200, 380), tau=self.rng.uniform(0.003, 0.006))
            if report_events:
                self.key_events.append(t)
            t += self.rng.uniform(0.08, 0.2)

    def click(self, t0, report_events=True):
        for dt in (0.0, self.rng.uniform(0.07, 0.15)):  # press and release haptics
            self.impulse(t0 + dt, self.rng.uniform(0.02, 0.06), freq=230, tau=0.006,
                         direction=(0.0, 0.2, 0.98))
            if report_events:
                self.key_events.append(t0 + dt)

    def lift(self, t0, dur, amp):
        i0, i1 = int(t0 * RATE), int((t0 + dur) * RATE)
        for i in range(i0, min(i1, self.n)):
            p = (i - i0) / max(1, i1 - i0)
            s = math.sin(math.pi * p)
            self.x[i] += amp * 0.6 * s * math.sin(2 * math.pi * 2.2 * p)
            self.y[i] += amp * 0.8 * s
            self.z[i] += -amp * 0.5 * s * s

    def music(self, t0, seconds, level=0.008, bpm=120, beat=0.02):
        i0, i1 = int(t0 * RATE), int((t0 + seconds) * RATE)
        for i in range(i0, min(i1, self.n)):
            tt = i * DT
            v = level * (math.sin(2 * math.pi * 110 * tt) * 0.6 + math.sin(2 * math.pi * 330 * tt + 1) * 0.4)
            self.z[i] += v + self.rng.gauss(0, level * 0.3)
        t = t0
        while t < t0 + seconds:
            self.impulse(t, beat * self.rng.uniform(0.7, 1.2), freq=70, tau=0.03, direction=(0, 0, 1))
            t += 60.0 / bpm


def run(scene, sensitivity=0.6, max_count=3, suppress_window=0.35, suppression=True):
    det = KnockDetector()
    det.sensitivity = sensitivity
    det.max_count = max_count
    out = []
    pulses = []
    clock = {"t": 0.0}
    events = sorted(scene.key_events)

    def suppressed():
        if not suppression:
            return False
        t = clock["t"]
        # last input event at or before now
        lo, hi = 0, len(events)
        while lo < hi:
            mid = (lo + hi) // 2
            if events[mid] <= t:
                lo = mid + 1
            else:
                hi = mid
        if lo == 0:
            return False
        return t - events[lo - 1] < suppress_window

    det.is_suppressed = suppressed
    det.on_knocks = lambda c, p: out.append((clock["t"], c, p))
    det.on_pulse = lambda p, a, r, f: pulses.append((clock["t"], p, a, r))
    for i in range(scene.n):
        t = i * DT
        clock["t"] = t
        det.process(t, scene.x[i], scene.y[i], scene.z[i])
    return out, pulses


def match(truth, out, tol=1.0):
    """Pair each intended sequence with the first detection within tol seconds after it starts."""
    used = set()
    results = []
    for t0, count in truth:
        hit = None
        for j, (t, c, p) in enumerate(out):
            if j in used:
                continue
            if t0 - 0.05 <= t <= t0 + tol:
                hit = j
                break
        if hit is None:
            results.append((t0, count, None))
        else:
            used.add(hit)
            results.append((t0, count, out[hit][1]))
    extras = [o for j, o in enumerate(out) if j not in used]
    return results, extras


failures = []


def check(name, cond, detail=""):
    status = "PASS" if cond else "FAIL"
    print(f"[{status}] {name} {detail}")
    if not cond:
        failures.append(name)


# 1. Idle with rare spikes: nothing should fire
for seed in range(3):
    s = Scene(60, seed)
    s.idle_spikes(per_second=0.2)
    out, _ = run(s)
    check(f"idle 60s seed{seed}", len(out) == 0, f"detections={out[:3]}")

# 2. Chassis knocks: single/double/triple at a range of strengths
for seed, amp in enumerate([0.035, 0.06, 0.12, 0.25, 0.4]):
    s = Scene(40, 100 + seed)
    s.idle_spikes()
    t = 1.0
    for count in [1, 2, 3, 1, 2, 3, 2, 1, 3, 2]:
        s.sequence(t, count, amp)
        t += 3.0
    out, _ = run(s)
    res, extras = match(s.truth, out)
    correct = sum(1 for _, c, got in res if got == c)
    strict = amp >= 0.06
    if not strict:
        print(f"[INFO] chassis knocks amp={amp} (near threshold) correct={correct}/{len(res)} extras={len(extras)}")
        continue
    check(f"chassis knocks amp={amp}", correct == len(res) and len(extras) <= 1,
          f"correct={correct}/{len(res)} extras={len(extras)} misses={[r for r in res if r[2] != r[1]]}")

# 3. Desk knocks next to the laptop (weaker)
for seed, amp in enumerate([0.03, 0.05, 0.08]):
    s = Scene(40, 200 + seed)
    s.idle_spikes()
    t = 1.0
    for count in [1, 2, 3, 2, 1, 3, 2, 2, 1, 3]:
        s.sequence(t, count, amp, desk=True)
        t += 3.0
    out, _ = run(s)
    res, extras = match(s.truth, out)
    correct = sum(1 for _, c, got in res if got == c)
    if amp < 0.05:
        print(f"[INFO] desk knocks amp={amp} (near threshold) correct={correct}/{len(res)} extras={len(extras)}")
        continue
    check(f"desk knocks amp={amp}", correct >= len(res) - 1 and len(extras) <= 1,
          f"correct={correct}/{len(res)} extras={len(extras)} misses={[r for r in res if r[2] != r[1]]}")

# 4. Very soft knocks need higher sensitivity
s = Scene(40, 300)
s.idle_spikes()
t = 1.0
for count in [1, 2, 3, 2, 1, 3, 2, 1, 3, 2]:
    s.sequence(t, count, 0.02, desk=True)
    t += 3.0
out, _ = run(s, sensitivity=0.85)
res, extras = match(s.truth, out)
correct = sum(1 for _, c, got in res if got == c)
print(f"[INFO] soft 0.02 g desk knocks @ sensitivity 0.85: correct={correct}/{len(res)} extras={len(extras)}")

# 5. Typing with key events: suppressed
s = Scene(40, 400)
s.typing(2.0, 30.0)
out, pulses = run(s)
check("typing (with key events)", len(out) == 0, f"detections={len(out)}")

# 6. Hard typing WITHOUT key events (e.g. suppression off): should rarely fire
s = Scene(40, 401)
s.typing(2.0, 30.0, report_events=False, lo=0.004, hi=0.02)
out, pulses = run(s, suppression=False)
check("light typing without suppression", len(out) <= 1, f"detections={len(out)}")

# 7. Trackpad clicks with mouse events: suppressed
s = Scene(40, 500)
t = 1.0
while t < 38:
    s.click(t)
    t += s.rng.uniform(0.6, 2.0)
out, _ = run(s)
check("trackpad clicks (with events)", len(out) == 0, f"detections={len(out)}")

# 8. Lifting / moving the laptop
s = Scene(40, 600)
for k in range(8):
    s.lift(2.0 + 4.5 * k, s.rng.uniform(0.3, 0.8), s.rng.uniform(0.1, 0.4))
out, pulses = run(s)
check("lifting / moving", len(out) == 0, f"detections={out}")

# 9. Music on the speakers
s = Scene(40, 700)
s.music(1.0, 38.0, level=0.008, bpm=120, beat=0.02)
out, _ = run(s)
check("music on speakers", len(out) <= 1, f"detections={len(out)}")

# 10. Knocks while music plays (should still mostly work)
s = Scene(40, 701)
s.music(1.0, 38.0, level=0.006, bpm=100, beat=0.012)
t = 2.0
for count in [1, 2, 3, 2, 1, 2, 3, 1, 2, 3]:
    s.sequence(t, count, 0.12)
    t += 3.5
out, _ = run(s)
res, extras = match(s.truth, out)
correct = sum(1 for _, c, got in res if got == c)
check("knocks over music", correct >= len(res) - 2, f"correct={correct}/{len(res)} extras={len(extras)}")

# 11. Latency: with max_count=1 a single knock fires quickly
s = Scene(10, 800)
s.sequence(2.0, 1, 0.1)
out, _ = run(s, max_count=1)
lat = (out[0][0] - 2.0) if out else None
check("single-only latency < 60 ms", lat is not None and lat < 0.06, f"latency={lat}")

# 12. Latency with max_count=3: single waits for the gap window
s = Scene(10, 801)
s.sequence(2.0, 1, 0.1)
out, _ = run(s, max_count=3)
lat = (out[0][0] - 2.0) if out else None
check("single with triple enabled fires < 0.5 s", lat is not None and lat < 0.5, f"latency={lat}")

# 13. Triple fires immediately on the third knock when max_count=3
s = Scene(10, 802)
s.sequence(2.0, 3, 0.1, spacing=(0.2, 0.2))
out, _ = run(s, max_count=3)
lat = (out[0][0] - 2.4) if out else None
check("triple fires right after 3rd knock", out and out[0][1] == 3 and lat < 0.06, f"out={out} latency={lat}")

# 14. Fast drumming (6 knocks in ~1 s) should not spray actions
s = Scene(10, 803)
t = 2.0
for k in range(8):
    s.knock(t, 0.1)
    t += 0.13
out, pulses = run(s)
check("drumming 8 fast knocks", len(out) <= 1, f"out={out}")


# ---------------------------------------------------------------------------
# Edge knocks. Synthetic model: a palm-rest knock shakes the laptop mostly up and down, while
# a knock on the left or right edge pushes it sideways and tips it slightly. Each run rotates
# everything by a random sensor orientation, and the first swing's direction may be random,
# because the app can't count on either.
def rotation(rng):
    u1, u2, u3 = rng.random(), rng.random(), rng.random()
    x = math.sqrt(1 - u1) * math.sin(2 * math.pi * u2)
    y = math.sqrt(1 - u1) * math.cos(2 * math.pi * u2)
    z = math.sqrt(u1) * math.sin(2 * math.pi * u3)
    w = math.sqrt(u1) * math.cos(2 * math.pi * u3)
    return [[1 - 2 * (y * y + z * z), 2 * (x * y - z * w), 2 * (x * z + y * w)],
            [2 * (x * y + z * w), 1 - 2 * (x * x + z * z), 2 * (y * z - x * w)],
            [2 * (x * z - y * w), 2 * (y * z + x * w), 1 - 2 * (x * x + y * y)]]


def knock_direction(kind, rng, jitter):
    if kind == "palm":
        d = [rng.choice([-1, 1]) * rng.uniform(0, 0.3), 0.15 + rng.gauss(0, jitter), -1.0]
    elif kind == "left":
        d = [1.0, rng.gauss(0, jitter), -0.25 + rng.gauss(0, jitter)]
    else:
        d = [-1.0, rng.gauss(0, jitter), -0.25 + rng.gauss(0, jitter)]
    n = math.sqrt(sum(v * v for v in d))
    return [v / n for v in d]


def edge_scene(seed, plan, R, random_phase, jitter=0.08):
    s = Scene(4 + 1.2 * len(plan), seed)
    rng = s.rng
    t = 1.0
    for kind in plan:
        d0 = knock_direction(kind, rng, jitter)
        d = [sum(R[i][j] * d0[j] for j in range(3)) for i in range(3)]
        amp = rng.uniform(0.05, 0.25) if kind == "palm" else rng.uniform(0.04, 0.2)
        freq, tau = rng.uniform(150, 260), rng.uniform(0.005, 0.010)
        phase = rng.uniform(0, 2 * math.pi) if random_phase else rng.gauss(0, 0.25)
        i0 = int(t * RATE)
        for k in range(int(tau * 8 * RATE) + 2):
            i = i0 + k
            if i >= s.n:
                break
            tt = k * DT
            v = amp * math.exp(-tt / tau) * math.sin(2 * math.pi * freq * tt + phase + math.pi / 2)
            s.x[i] += v * d[0]
            s.y[i] += v * d[1]
            s.z[i] += v * d[2]
        t += 1.2
    return s


def edge_run(seed, random_phase):
    """Teach 4 of each kind, then knock 30 more. Returns counts of what went wrong."""
    rng = random.Random(seed)
    R = rotation(rng)
    n = EdgeModel.EXAMPLES_PER_KIND
    teach = ["palm"] * n + ["left"] * n + ["right"] * n
    test = [rng.choice(["palm", "palm", "left", "right"]) for _ in range(30)]
    sc = edge_scene(seed + 1, teach + test, R, random_phase)

    # Pass 1: collect the teaching examples with edge detection off, like the app does.
    det = KnockDetector()
    feats = []
    det.on_pulse = lambda p, a, r, f: feats.append(f) if a else None
    for i in range(sc.n):
        det.process(i * DT, sc.x[i], sc.y[i], sc.z[i])
    if len(feats) != len(teach) + len(test):
        return None
    model = EdgeModel.train(feats[0:n], feats[n:2 * n], feats[2 * n:3 * n])

    # Pass 2: run the test knocks with the model live and see what fires.
    events = []
    det = KnockDetector()
    det.max_count = 3
    det.edge_model = model
    clock = {"t": 0.0}
    det.on_edge = lambda side, p: events.append((clock["t"], side))
    det.on_knocks = lambda c, p: events.append((clock["t"], "palm x%d" % c))
    start = int((1.0 + 1.2 * len(teach) - 0.5) * RATE)
    for i in range(start, sc.n):
        clock["t"] = i * DT
        det.process(clock["t"], sc.x[i], sc.y[i], sc.z[i])
    false_edge = missed = wrong = 0
    t0 = 1.0 + 1.2 * len(teach)
    for k, truth in enumerate(test):
        tk = t0 + 1.2 * k
        got = [e for tt, e in events if tk - 0.05 <= tt <= tk + 0.9]
        if truth == "palm":
            if any(g in ("left", "right") for g in got):
                false_edge += 1
        else:
            if truth not in got:
                if any(g in ("left", "right") for g in got):
                    wrong += 1
                else:
                    missed += 1
    palms = test.count("palm")
    return false_edge, palms, missed, wrong, len(test) - palms


for random_phase in (False, True):
    totals = [0, 0, 0, 0, 0]
    for k in range(8):
        r = edge_run(4000 + 31 * k, random_phase)
        if r is None:
            totals[2] += 99
            continue
        totals = [a + b for a, b in zip(totals, r)]
    fe, palms, missed, wrong, edges = totals
    label = "random first swing" if random_phase else "steady first swing"
    check(f"edge knocks ({label}): palm knocks never fire edge actions", fe == 0, f"{fe}/{palms}")
    check(f"edge knocks ({label}): edges caught on the right side", missed + wrong <= max(1, edges // 30),
          f"missed {missed}, wrong side {wrong}, of {edges}")

# Without a taught model, every knock is a normal knock.
sc = edge_scene(5001, ["left", "right", "palm"], rotation(random.Random(5000)), False)
det = KnockDetector()
det.max_count = 1
fired = []
det.on_edge = lambda side, p: fired.append(side)
det.on_knocks = lambda c, p: fired.append("palm")
for i in range(sc.n):
    det.process(i * DT, sc.x[i], sc.y[i], sc.z[i])
check("no edge actions until taught", fired == ["palm", "palm", "palm"], f"fired={fired}")

print()
print("FAILED:" if failures else "ALL PASSED", failures)
sys.exit(1 if failures else 0)
