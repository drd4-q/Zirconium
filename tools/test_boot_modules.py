#!/usr/bin/env python3
"""Compare Multiboot module sizes and SHA-256 digests with the host files."""
import argparse
import hashlib
from pathlib import Path
import shutil
import tempfile

from test_disk_safety import Guest, PROMPT

ROOT = Path(__file__).resolve().parents[1]


def boot(iso, firmware, files):
    with Guest(iso, [], firmware) as guest:
        lines = guest.read_until(PROMPT).decode(errors="replace").splitlines()
    markers = [line for line in lines if line.startswith("[MODULE] ")]
    expected = [f"[MODULE] count={len(files)}"]
    for name, path in files:
        data = path.read_bytes()
        expected.append(f"[MODULE] {name} bytes={len(data)} sha256={hashlib.sha256(data).hexdigest()}")
    assert markers == expected, f"{iso}: expected {expected!r}, got {markers!r}"
    print(f"[OK] {iso.name} ({'UEFI' if firmware else 'BIOS'})")
    print(*markers, sep="\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--iso", type=Path, action="append", required=True,
                        help="production ISO to verify, may be given more than once")
    parser.add_argument("--kernel", type=Path, default=ROOT / "zig-out/bin/kernel")
    parser.add_argument("--legacy-iso", type=Path, help="optional ISO using a config without modules")
    parser.add_argument("--ovmf-code", type=Path, help="OVMF firmware for an additional UEFI boot")
    parser.add_argument("--ovmf-vars", type=Path, help="matching OVMF variable store template")
    args = parser.parse_args()
    if bool(args.ovmf_code) != bool(args.ovmf_vars):
        parser.error("--ovmf-code and --ovmf-vars must be supplied together")
    files = [("kernel.bin", args.kernel), ("BOOTX64.EFI", ROOT / "limine/BOOTX64.EFI"),
             ("limine.conf", ROOT / "limine.conf")]

    for iso in args.iso:
        boot(iso, [], files)
    if args.legacy_iso:
        boot(args.legacy_iso, [], [])

    if args.ovmf_code:
        with tempfile.TemporaryDirectory(prefix="zirconium-module-ovmf-") as tmp:
            variables = Path(tmp) / "vars.fd"
            shutil.copyfile(args.ovmf_vars, variables)
            firmware = [
                "-drive", f"if=pflash,unit=0,format=raw,readonly=on,file={args.ovmf_code}",
                "-drive", f"if=pflash,unit=1,format=raw,file={variables}",
            ]
            boot(args.iso[0], firmware, files)


if __name__ == "__main__":
    main()
