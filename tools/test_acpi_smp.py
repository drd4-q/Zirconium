#!/usr/bin/env python3
"""Check Limine ACPI handoff and AP startup on SeaBIOS and OVMF."""
import argparse
from pathlib import Path
import shutil
import tempfile

from test_disk_safety import Guest, PROMPT


def boot(iso, name, firmware):
    with Guest(iso, [], ["-smp", "4", *firmware]) as guest:
        log = guest.read_until(PROMPT).decode(errors="replace")
    markers = ["[ACPI] RSDP at 0x", "[SMP] AP CPU 1 online"]
    if firmware:
        markers.append("[ACPI] Using Multiboot 2 RSDP")
    for marker in markers:
        if marker not in log:
            raise AssertionError(f"{name}: missing {marker}\n{log}")
    print(f"[OK] {name}")
    for line in log.splitlines():
        if line.startswith(("[ACPI]", "[SMP] AP CPU")):
            print(line)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--iso", type=Path, default=Path("kernel.iso"))
    parser.add_argument("--ovmf-code", type=Path, required=True)
    parser.add_argument("--ovmf-vars", type=Path, required=True)
    args = parser.parse_args()
    boot(args.iso, "SeaBIOS", [])
    with tempfile.TemporaryDirectory() as tmp:
        variables = Path(tmp) / "vars.fd"
        shutil.copyfile(args.ovmf_vars, variables)
        boot(args.iso, "OVMF", [
            "-drive", f"if=pflash,unit=0,format=raw,readonly=on,file={args.ovmf_code}",
            "-drive", f"if=pflash,unit=1,format=raw,file={variables}",
        ])


if __name__ == "__main__":
    main()
