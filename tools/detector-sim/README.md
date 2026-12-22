# Detector simulation

`detector.py` is a line-for-line Python copy of `app/Sources/KnockDetector.swift`.
`sim.py` feeds it synthetic 805 Hz sensor data (idle noise, chassis and desk knocks,
typing, trackpad clicks, lifting the laptop, music) and checks what it detects.

    python3 sim.py

If you change a constant in the Swift detector, change it here too and rerun.
