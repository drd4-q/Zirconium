#!/usr/bin/env python3
"""Install from a production ISO, then boot only the resulting temporary disk."""
import argparse
from pathlib import Path
import shutil
import tempfile

from test_disk_safety import Guest, disk, drive, sha, transport

ROOT = Path(__file__).resolve().parents[1]
SIZE = 64 * 1024 * 1024


def firmware(args, directory):
    variables = directory / "vars.fd"
    shutil.copyfile(args.ovmf_vars, variables)
    return ["-drive", f"if=pflash,unit=0,format=raw,readonly=on,file={args.ovmf_code}",
            "-drive", f"if=pflash,unit=1,format=raw,file={variables}"]


def modules(log):
    result = [line for line in log.splitlines() if line.startswith(b"[MODULE] ") and b"sha256=" in line]
    assert len(result) == 3, log[-1400:]
    return result


def first_boot(guest, hostname="zirconium", network="static"):
    log = guest.read_until(b"[SETUP] Machine name [zirconium]: ")
    log += guest.command(hostname, b"[SETUP] Network dhcp/static [static]: ")
    log += guest.command(network)
    assert b"[SETUP] Saved" in log, log[-1600:]
    guest.command("console serial on")
    return log


def test(args, directory, profile):
    target = directory / "target.img"
    with target.open("wb") as image:
        image.truncate(SIZE)
    other = disk(directory / "other.img")
    before, other_hash = sha(target), sha(other)
    name, devices = transport(profile)
    extra = ["-device", "virtio-blk-pci,drive=other"]
    small = "virtio-blk1" if profile == "virtio" else "virtio-blk"
    with Guest(args.iso, drive(target, "target") + drive(other, "other"),
               devices + extra + firmware(args, directory), timeout=120) as guest:
        source = modules(guest.ready())
        listing = guest.command("lsblk")
        assert f"{name}  disk  {SIZE}  no  rw".encode() in listing, listing
        output = guest.command(f"install {small}")
        assert b"disk too small" in output, output
        command = f"install {name}"
        prompt = guest.command(command, b"Type yes: ")
        assert f"{name} ({SIZE} bytes)".encode() in prompt, prompt
        assert b"install: cancelled" in guest.command("YES")
        assert sha(target) == before
        guest.command(command, b"Type yes: ")
        output = guest.command("yes")
        assert b"SHA-256 verified for all installed files. UEFI installation complete" in output, output
        print(f"[OK] {profile}: capacity, cancellation, GPT, FAT32 and SHA-256")
        assert b"select a whole disk" in guest.command(command + "p1")
        guest.poweroff()
    assert sha(other) == other_hash

    # A clean variable store proves the default EFI path works without NVRAM.
    with Guest(None, drive(target, "target"), devices + firmware(args, directory), timeout=60) as guest:
        log = first_boot(guest)
        # The installed menu is prefixed with the GPT disk ID.
        assert modules(log)[:2] == source[:2], log[-1400:]
        assert b"[SYSTEM] Host zirconium" in log, log[-1400:]
        assert b"[FAT32] Mounted" in log, log[-1400:]
        output = guest.command(f"install {name}")
        assert b"mounted filesystem" in output, output
        guest.poweroff()
    print(f"[OK] {profile}: OVMF disk-only boot to shell, matching modules, mounted disk refused")


def failure_cases(args, directory):
    target = directory / "errors.img"
    with target.open("wb") as image:
        image.truncate(SIZE)
    before = sha(target)
    name, devices = transport("virtio")
    command = f"install {name}"
    with Guest(args.iso, drive(target, "target"), devices) as guest:
        guest.ready()
        assert b"boot in UEFI mode first" in guest.command(command)
        guest.poweroff()
    assert sha(target) == before
    print("[OK] BIOS refused without writing")

    rule = directory / "flush.conf"
    rule.write_text('[inject-error]\nevent = "flush_to_disk"\niotype = "flush"\nerrno = "5"\n')
    with Guest(args.iso, drive(target, "target", f"blkdebug:{rule}:{target}"),
               devices + firmware(args, directory), timeout=45) as guest:
        guest.ready()
        guest.command(command, b"Type yes: ")
        output = guest.command("yes")
        assert b"install: GPT: FlushFailed" in output and b"formatting" not in output, output
        guest.poweroff()
    with target.open("rb") as image:
        assert image.read(512) == bytes(512)  # primary table was never published
    print("[OK] GPT flush failure stopped installation before FAT32")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--iso", type=Path, default=ROOT / "kernel.iso")
    parser.add_argument("--ovmf-code", type=Path, required=True)
    parser.add_argument("--ovmf-vars", type=Path, required=True)
    parser.add_argument("--profile", choices=("virtio", "ahci", "nvme", "usb", "all"), default="virtio")
    parser.add_argument("--errors", action="store_true", help="also test BIOS refusal and a GPT flush failure")
    args = parser.parse_args()
    if args.errors:
        with tempfile.TemporaryDirectory(prefix="zirconium-install-errors-") as tmp:
            failure_cases(args, Path(tmp))
    for profile in (("virtio", "ahci", "nvme", "usb") if args.profile == "all" else (args.profile,)):
        with tempfile.TemporaryDirectory(prefix="zirconium-install-") as tmp:
            test(args, Path(tmp), profile)


if __name__ == "__main__":
    main()
