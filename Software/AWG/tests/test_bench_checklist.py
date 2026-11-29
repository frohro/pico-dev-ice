#!/usr/bin/env python3
"""Print a repeatable AWG bench acceptance checklist."""

CHECKS = [
    "Confirm AWG_OUT/J5 population and identify the assembled analog path.",
    "Confirm MS9708 setup/hold convention and DAC_CLK polarity.",
    "Start with output disabled and verify midscale DAC code 0x80.",
    "Verify all eight DAC data pins and DAC_CLK with a probe/scope.",
    "Verify ramp mode monotonicity and wrap behavior.",
    "Verify fixed high-code test mode.",
    "Verify sine frequency accuracy at 1 kHz.",
    "Verify square duty cycle and rise/fall behavior.",
    "Verify triangle linearity.",
    "Verify sawtooth ramp direction and reset continuity.",
    "Verify amplitude scaling and clipping at maximum code.",
    "Verify output disable returns immediately to 0x80.",
    "Verify USB disconnect/reset behavior keeps the output disabled.",
    "Measure harmonics/spurs with spectrum analyzer or SDR.",
]


def main() -> int:
    print("Pico-Dev-iCE AWG bench acceptance")
    for index, check in enumerate(CHECKS, 1):
        print(f"[{index:02d}] [ ] {check}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
