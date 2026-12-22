"""Reference implementation of the Thunk knock detector.

Mirrors app/Sources/KnockDetector.swift line for line so the Swift logic can be
validated against simulated sensor data on a machine without a Mac.
"""
import math


class KnockDetector:
    # Tuning (time in seconds, amplitude in g)
    GRAVITY_ALPHA = 0.004      # ~0.3 s time constant at 805 Hz
    NOISE_ALPHA = 0.002        # ~0.6 s time constant
    NOISE_MULT = 5.0           # threshold sits this far above the running noise floor
    NOISE_MIN = 0.002
    NOISE_MAX = 0.02
    ENV_TAU = 0.006            # peak-hold envelope decay, bridges zero crossings in the ring
    QUIET_FRACTION = 0.3       # pulse ends when envelope falls below this share of its peak
    QUIET_SAMPLES = 4
    MAX_PULSE = 0.15           # longer than this is motion (lifting, moving), not a knock
    REFRACTORY = 0.06          # dead time after a pulse ends
    MOTION_HOLDOFF = 0.25      # dead time after rejecting a slow motion
    GAP = 0.40                 # max time between knocks in one sequence
    COOLDOWN = 0.35            # after an early (max-count) emit, ignore stray extra knocks
    EDGE_COOLDOWN = 0.3        # after an edge knock, ignore its echoes
    BURST_WINDOW = 1.5
    BURST_COUNT = 5
    BURST_LOCKOUT = 1.5
    ATTACK_WINDOW = 0.03       # how much of each spike describes its shape
    ATTACK_TAU = 0.011

    def __init__(self):
        self.sensitivity = 0.6
        self.max_count = 3
        self.is_suppressed = lambda: False
        self.edge_model = None
        self.on_knocks = None          # (count, peak)
        self.on_edge = None            # (side, peak)
        self.on_pulse = None           # (peak, accepted, reason, moments)
        self.reset()

    # threshold from sensitivity: 0 -> 0.08 g, 1 -> 0.012 g, log scale
    def base_threshold(self):
        s = min(max(self.sensitivity, 0.0), 1.0)
        return 0.08 * math.pow(0.012 / 0.08, s)

    # how far above the noise floor a knock must be; relaxes only at high sensitivity
    def noise_mult(self):
        s = min(max(self.sensitivity, 0.0), 1.0)
        return self.NOISE_MULT if s <= 0.6 else self.NOISE_MULT - (s - 0.6) * 5.0

    def reset(self):
        self.initialized = False
        self.gx = self.gy = self.gz = 0.0
        self.noise = 0.005
        self.env = 0.0
        self.last_t = 0.0
        self.in_pulse = False
        self.pulse_start = 0.0
        self.pulse_peak = 0.0
        self.quiet_count = 0
        self.ignore_until = 0.0
        self.count = 0
        self.group_peak = 0.0
        self.deadline = 0.0
        self.impulses = []
        self.suppress_until = 0.0
        self.threshold = self.base_threshold()
        self.m = [0.0] * 6          # xx, yy, zz, xy, xz, yz

    def suppress(self, until):
        self.suppress_until = max(self.suppress_until, until)

    def process(self, t, x, y, z):
        if not self.initialized:
            self.gx, self.gy, self.gz = x, y, z
            self.last_t = t
            self.initialized = True
            return
        dt = t - self.last_t
        if dt <= 0 or dt > 0.5:
            dt = 1.0 / 805.0
        self.last_t = t

        a = self.GRAVITY_ALPHA
        self.gx += a * (x - self.gx)
        self.gy += a * (y - self.gy)
        self.gz += a * (z - self.gz)
        hx, hy, hz = x - self.gx, y - self.gy, z - self.gz
        m = math.sqrt(hx * hx + hy * hy + hz * hz)

        self.env = max(m, self.env * math.exp(-dt / self.ENV_TAU))
        thr = max(self.base_threshold(), self.noise_mult() * self.noise)
        self.threshold = thr

        if self.in_pulse:
            self.pulse_peak = max(self.pulse_peak, m)
            self._accumulate(t, hx, hy, hz)
            if t - self.pulse_start > self.MAX_PULSE:
                self.in_pulse = False
                self.ignore_until = t + self.MOTION_HOLDOFF
                self.count = 0                      # motion breaks any sequence in progress
                self._pulse(self.pulse_peak, False, "motion", self._feature())
            elif self.env < max(self.QUIET_FRACTION * self.pulse_peak, 0.5 * thr):
                self.quiet_count += 1
                if self.quiet_count >= self.QUIET_SAMPLES:
                    self.in_pulse = False
                    self.ignore_until = t + self.REFRACTORY
                    self._finish_pulse(t)
            else:
                self.quiet_count = 0
        else:
            if m < thr:
                self.noise += self.NOISE_ALPHA * (m - self.noise)
                self.noise = min(max(self.noise, self.NOISE_MIN), self.NOISE_MAX)
            if m > thr and t >= self.ignore_until:
                self.in_pulse = True
                self.pulse_start = t
                self.pulse_peak = m
                self.quiet_count = 0
                self.m = [0.0] * 6
                self._accumulate(t, hx, hy, hz)

        if self.count > 0 and not self.in_pulse and t > self.deadline:
            self._emit(t, early=False)

    def _accumulate(self, t, hx, hy, hz):
        age = t - self.pulse_start
        if age > self.ATTACK_WINDOW:
            return
        w = math.exp(-age / self.ATTACK_TAU)
        m = self.m
        m[0] += hx * hx * w
        m[1] += hy * hy * w
        m[2] += hz * hz * w
        m[3] += hx * hy * w
        m[4] += hx * hz * w
        m[5] += hy * hz * w

    def _feature(self):
        total = self.m[0] + self.m[1] + self.m[2]
        if total <= 0:
            return [0.0] * 6
        return [v / total for v in self.m]

    def _finish_pulse(self, t):
        peak = self.pulse_peak
        feature = self._feature()
        if t < self.suppress_until:
            self._pulse(peak, False, "lockout", feature)
            return
        if self.is_suppressed():
            self._pulse(peak, False, "typing", feature)
            return
        # burst guard: lots of impulses in a short window is drumming, music or typing
        self.impulses = [p for p in self.impulses if t - p < self.BURST_WINDOW]
        self.impulses.append(t)
        if len(self.impulses) >= self.BURST_COUNT:
            self.impulses = []
            self.count = 0
            self.suppress_until = t + self.BURST_LOCKOUT
            self._pulse(peak, False, "burst", feature)
            return
        self._pulse(peak, True, "", feature)

        if self.edge_model is not None:
            side = self.edge_model.edge_side(feature)
            if side is not None:
                if self.count > 0:
                    self._emit(t, early=False)
                self.ignore_until = max(self.ignore_until, t + self.EDGE_COOLDOWN)
                if self.on_edge:
                    self.on_edge(side, peak)
                return

        self.count += 1
        self.group_peak = max(self.group_peak, peak) if self.count > 1 else peak
        self.deadline = self.pulse_start + self.GAP
        if self.count >= self.max_count:
            self._emit(t, early=True)

    def _emit(self, t, early):
        count, peak = self.count, self.group_peak
        self.count = 0
        self.group_peak = 0.0
        if early:
            self.ignore_until = max(self.ignore_until, t + self.COOLDOWN)
        if self.on_knocks:
            self.on_knocks(count, peak)

    def _pulse(self, peak, accepted, reason, feature):
        if self.on_pulse:
            self.on_pulse(peak, accepted, reason, feature)


class EdgeModel:
    """Mirrors EdgeModel in KnockDetector.swift."""
    EXAMPLES_PER_KIND = 4
    MARGIN = 1.0

    def __init__(self, palm, left, right, spread):
        self.palm, self.left, self.right, self.spread = palm, left, right, spread

    @classmethod
    def train(cls, palm, left, right):
        pm, pv = cls._mean_var(palm)
        lm, lv = cls._mean_var(left)
        rm, rv = cls._mean_var(right)
        pooled = [(a + b + c) / 3 for a, b, c in zip(pv, lv, rv)]
        floor = 0.01 + 0.1 * sum(pooled) / max(len(pooled), 1)
        return cls(pm, lm, rm, [p + floor for p in pooled])

    def distance(self, moments, mean):
        return sum((moments[i] - mean[i]) ** 2 / self.spread[i] for i in range(min(len(moments), len(mean))))

    def edge_side(self, moments):
        to_palm = self.distance(moments, self.palm)
        to_left = self.distance(moments, self.left)
        to_right = self.distance(moments, self.right)
        side = "left" if to_left < to_right else "right"
        return side if min(to_left, to_right) + self.MARGIN < to_palm else None

    @staticmethod
    def _mean_var(samples):
        width = len(samples[0]) if samples else 6
        n = len(samples)
        mean = [sum(s[i] for s in samples) / n for i in range(width)] if n else [0.0] * width
        var = [sum((s[i] - mean[i]) ** 2 for s in samples) / (n - 1) for i in range(width)] if n > 1 else [0.0] * width
        return mean, var
