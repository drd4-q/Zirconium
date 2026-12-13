#!/usr/bin/env python3
"""Boot BIOS and optionally OVMF on QEMU pc/q35 and check guest poweroff."""
import argparse
from pathlib import Path
import shutil
import tempfile

from test_disk_safety import Guest

ROOT = Path(__file__).resolve().parents[1]


def poweroff(iso, machine, firmware=()):
    # A reset must reboot the guest instead of counting as QEMU exiting.
    with Guest(iso, [], ["-action", "reboot=reset", "-machine", machine, *firmware]) as guest:
        guest.ready()
        guest.poweroff()
    print(f"[OK] {'OVMF' if firmware else 'BIOS'} {machine}: guest poweroff exited QEMU")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--iso", type=Path, default=ROOT / "kernel.iso")
    parser.add_argument("--ovmf-code", type=Path)
    parser.add_argument("--ovmf-vars", type=Path)
    args = parser.parse_args()
    if bool(args.ovmf_code) != bool(args.ovmf_vars):
        parser.error("--ovmf-code and --ovmf-vars must be supplied together")

    for machine in ("pc", "q35"):
        poweroff(args.iso, machine)
        if args.ovmf_code:
            with tempfile.TemporaryDirectory(prefix="zirconium-power-") as tmp:
                variables = Path(tmp) / "vars.fd"
                shutil.copyfile(args.ovmf_vars, variables)
                poweroff(args.iso, machine, [
                    "-drive", f"if=pflash,unit=0,format=raw,readonly=on,file={args.ovmf_code}",
                    "-drive", f"if=pflash,unit=1,format=raw,file={variables}",
                ])


if __name__ == "__main__":
    main()
