#!/usr/bin/env python3
"""Boot a fresh installation repeatedly and verify settings, files and kernel rotation."""
import argparse
import hashlib
import socket
import time
from pathlib import Path
import subprocess
import sys
import tempfile

from test_disk_safety import Guest, drive, transport
from test_fat32_log import read_fat32_path
from test_install import check_root, ROOT, SIZE, firmware, first_boot, modules


def test(args, directory):
    image = directory / "system.img"
    with image.open("wb") as f:
        f.truncate(SIZE)

    def boot(iso=None, extra=()):
        devices = transport("virtio")[1] + firmware(args, directory)
        return Guest(iso, drive(image, "target"), [*devices, *extra], timeout=90)

    with boot(args.iso) as guest:
        original = modules(guest.ready())[0]
        guest.command("install virtio-blk", b"Type yes: ")
        result = guest.command("yes")
        assert b"UEFI installation complete" in result, result
        guest.poweroff()

    with boot() as guest:
        log = first_boot(guest, "atlas", "static")
        assert b"[SYSTEM] Host atlas" in log, log[-1200:]
        guest.command("write /home/note.txt persistent-home")
        guest.command("write /bin/demo.txt persistent-bin")
        assert b"InvalidHostname" in guest.command("settings hostname bad/name")
        assert b"InvalidMultibootKernel" in guest.command("update /home/note.txt")
        assert b"800x600" in guest.command("resolution 800x600")
        assert b"saved" in guest.command("settings autostart set STARTED=ready")
        assert b"saved" in guest.command("settings network dhcp")
        guest.poweroff()
    root = check_root(image, directory)
    for path, content in (("home/note.txt", b"persistent-home"), ("bin/demo.txt", b"persistent-bin")):
        assert subprocess.check_output(["debugfs", "-R", "cat /" + path, root]) == content
    print("[OK] wizard, ext4 home and bin, invalid settings and kernel refused")

    def check(guest, expected):
        log = guest.ready()
        assert b"[SETUP]" not in log and modules(log)[0] == expected, log[-1800:]
        assert b"[SYSTEM] Host atlas viewport 800x600 network dhcp" in log, log[-1800:]
        assert b"[DHCP] Lease acquired: IP=" in log, log[-1500:]
        for cmd, marker in (("cat /etc/hostname", b"atlas"), ("cat /home/note.txt", b"persistent-home"),
                            ("cat /bin/demo.txt", b"persistent-bin"), ("echo $STARTED", b"ready"),
                            ("echo $HOME", b"/home"), ("echo $HOSTNAME", b"atlas")):
            output = guest.command(cmd)
            assert marker in output, (cmd, output)

    with boot() as guest:
        check(guest, original)
        guest.poweroff()
    print("[OK] reboot: hostname, DHCP, viewport, autostart and files restored")

    # Keep executable code identical but give the candidate a distinct module digest.
    candidate = directory / "candidate.bin"
    candidate.write_bytes(args.kernel.read_bytes() + b"Zirconium update test\n")
    new_iso = directory / "candidate.iso"
    subprocess.run([sys.executable, ROOT / "tools/mkiso.py", "--kernel", candidate, "--output", new_iso],
                   check=True, stdout=subprocess.DEVNULL)
    with boot(new_iso) as guest:
        log = guest.ready()
        assert b"[SETUP]" not in log and b"[SYSTEM] Host atlas" not in log
        upgraded = modules(log)[0]
        assert upgraded != original
        guest.command("update", b"Type yes: ")
        assert b"cancelled" in guest.command("no")
        guest.command("update", b"Type yes: ")
        output = guest.command("yes")
        assert b"SHA-256 verified" in output, output
        guest.poweroff()
    for name, marker in (("kernel.bin", original), ("kernel2.bin", upgraded)):
        assert hashlib.sha256(read_fat32_path(image, "boot/" + name)).hexdigest().encode() in marker

    if args.check_menu:
        monitor = directory / "monitor"
        with boot(extra=["-monitor", f"unix:{monitor},server=on,wait=off"]) as guest:
            # Limine 8.7 under OVMF emits a cursor escape for each character.
            # Wait for the last column of its keyboard help before sending keys.
            guest.read_until(b"BdsDxe: starting")
            guest.read_until(b"\x1b[04;77H")
            with socket.socket(socket.AF_UNIX) as control:
                control.connect(str(monitor))
                time.sleep(0.7)
                control.sendall(b"sendkey down\n")
                time.sleep(0.7)
                control.sendall(b"sendkey ret\n")
                check(guest, original)
                guest.poweroff()
        print("[OK] Limine previous kernel selected by keyboard, original digest restored")

    with boot() as guest:
        check(guest, upgraded)
        menu = guest.command("cat /mnt/disk/limine.conf")
        assert b"/Zirconium previous kernel\nprotocol: multiboot2\npath: boot():/boot/kernel.bin" in menu.replace(b"\r", b""), menu
        guest.command("update /mnt/disk/boot/kernel.bin", b"Type yes: ")
        output = guest.command("yes")
        assert b"SHA-256 verified" in output, output
        guest.poweroff()
    with boot() as guest:
        check(guest, original)
        menu = guest.command("cat /mnt/disk/limine.conf")
        assert b"/Zirconium previous kernel\nprotocol: multiboot2\npath: boot():/boot/kernel2.bin" in menu.replace(b"\r", b""), menu
        guest.poweroff()
    check_root(image, directory)
    print("[OK] ISO update, disk-only boot, previous menu entry, file update and reboot")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--iso", type=Path, default=ROOT / "kernel.iso")
    parser.add_argument("--kernel", type=Path, default=ROOT / "zig-out/bin/kernel")
    parser.add_argument("--ovmf-code", required=True, type=Path)
    parser.add_argument("--ovmf-vars", required=True, type=Path)
    parser.add_argument("--check-menu", action="store_true",
                        help="use a local QEMU monitor to select the previous kernel in Limine 8.7")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="zirconium-persistence-") as tmp:
        test(args, Path(tmp))


if __name__ == "__main__":
    main()
