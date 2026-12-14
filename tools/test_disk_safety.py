#!/usr/bin/env python3
"""Test mkfs selection, mount refusal and I/O errors on temporary QEMU images."""
import argparse
import hashlib
import os
from pathlib import Path
import selectors
import struct
import subprocess
import tempfile
import time

from test_runner import find_qemu


PROMPT = b"[SERIAL] zirc> "
SECTOR = 512
IMAGE_SIZE = 16 * 1024 * 1024


class Guest:
    def __init__(self, iso, drives, devices, timeout=20):
        self.timeout = timeout
        boot = ["-cdrom", str(iso), "-boot", "d"] if iso else ["-boot", "c"]
        self.process = subprocess.Popen(
            [find_qemu(), *boot, "-m", "512M",
             "-display", "none", "-serial", "stdio", "-no-reboot",
             "-netdev", "user,id=net", "-device", "e1000,netdev=net",
             *drives, *devices],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        )
        self.selector = selectors.DefaultSelector()
        self.selector.register(self.process.stdout, selectors.EVENT_READ)
        self.pending = b""

    def __enter__(self):
        return self

    def __exit__(self, *_):
        if self.process.poll() is None:
            self.process.terminate()
            try:
                self.process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait()
        self.selector.close()
        self.process.stdin.close()
        self.process.stdout.close()

    def read_until(self, marker):
        deadline = time.monotonic() + self.timeout
        while marker not in self.pending:
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not self.selector.select(remaining):
                raise AssertionError(f"timed out waiting for {marker!r}: {self.pending[-2200:]!r}")
            chunk = os.read(self.process.stdout.fileno(), 65536)
            if not chunk:
                raise AssertionError(f"QEMU exited: {self.pending[-2200:]!r}")
            self.pending += chunk
        end = self.pending.index(marker) + len(marker)
        response, self.pending = self.pending[:end], self.pending[end:]
        return response

    def command(self, line, expected=PROMPT):
        for byte in (line + "\r").encode("ascii"):
            self.process.stdin.write(bytes([byte]))
            self.process.stdin.flush()
            time.sleep(0.015)
        return self.read_until(expected)

    def ready(self):
        boot = self.read_until(PROMPT)
        self.command("console serial on")
        return boot

    def poweroff(self):
        self.command("poweroff", b"Powering off")
        assert self.process.wait(timeout=6) == 0


def disk(path):
    with path.open("wb") as image:
        image.truncate(IMAGE_SIZE)
        image.seek(4096)
        image.write(b"unaltered test image")
    return path


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def drive(path, drive_id, backend=None):
    return ["-drive", f"if=none,id={drive_id},format=raw,cache=writeback,werror=report,file={backend or path}"]


def transport(profile):
    if profile == "virtio":
        return "virtio-blk", ["-device", "virtio-blk-pci,drive=target"]
    if profile == "nvme":
        return "nvme0n1", ["-device", "nvme,serial=ZIRCONIUM15,drive=target"]
    if profile == "ahci":
        return "ahci0", ["-device", "ich9-ahci,id=sata",
                         "-device", "ide-hd,drive=target,bus=sata.0"]
    return "usb-disk0", ["-device", "qemu-xhci,id=xhci",
                         "-device", "usb-storage,drive=target,bus=xhci.0"]


def selection(iso, directory, profile):
    target = disk(directory / "target.img")
    other = disk(directory / "other.img")
    before_target, before_other = sha(target), sha(other)
    name, devices = transport(profile)
    other_device = ["-device", "virtio-blk-pci,drive=other"]
    other_name = "virtio-blk"
    if profile == "virtio":
        # Use slot 1 as the target so a formatter hardwired to slot 0 fails.
        name = "virtio-blk1"
    with Guest(iso, drive(target, "target") + drive(other, "other"), other_device + devices) as guest:
        guest.ready()
        listing = guest.command("lsblk").decode(errors="replace")
        for device_name in (name, other_name):
            assert f"{device_name}  disk  {IMAGE_SIZE}  no  rw" in listing, listing
        assert b"Usage: mkfs <device>" in guest.command("mkfs")
        assert b"mkfs: device not found" in guest.command("mkfs missing")
        warning = guest.command(f"mkfs {name}", b"Type yes: ")
        assert f"Format {name} as FAT16 ({IMAGE_SIZE} bytes)".encode() in warning, warning
        assert b"mkfs: cancelled" in guest.command("YES")
        assert sha(target) == before_target and sha(other) == before_other
        guest.command(f"mkfs {name}", b"Type yes: ")
        assert b"mkfs: FAT16 format complete" in guest.command("yes")
        guest.poweroff()
    after_target, after_other = sha(target), sha(other)
    assert after_target != before_target and after_other == before_other
    assert target.read_bytes()[54:62] == b"FAT16   "
    check = subprocess.run(["fsck.fat", "-n", str(target)], capture_output=True, text=True)
    assert check.returncode == 0, check.stdout + check.stderr
    print(f"PASS {profile}: selected image changed, other SHA-256 stayed {after_other}")


def mounted_partition(iso, directory):
    volume = disk(directory / "volume.img")
    subprocess.run(["mkfs.fat", "-F", "16", str(volume)], check=True, stdout=subprocess.DEVNULL)
    image = directory / "partitioned.img"
    mbr = bytearray(SECTOR)
    sectors = IMAGE_SIZE // SECTOR
    sibling_start = 2048 + sectors
    struct.pack_into("<B3xB3xII", mbr, 446, 0, 0x06, 2048, sectors)
    struct.pack_into("<B3xB3xII", mbr, 462, 0, 0x06, sibling_start, sectors)
    mbr[510:512] = b"\x55\xaa"
    with image.open("wb") as output:
        output.write(mbr)
        output.seek(2048 * SECTOR)
        output.write(volume.read_bytes())
        output.truncate((sibling_start + sectors) * SECTOR)
    with Guest(iso, drive(image, "target"), transport("virtio")[1]) as guest:
        boot = guest.ready()
        assert b"[FAT16] Auto-mounted" in boot, boot[-2200:]
        assert b"virtio-blkp1  part/virtio-blk  16777216  yes  rw" in guest.command("lsblk")
        for target in ("virtio-blk", "virtio-blkp1"):
            assert b"mounted filesystem overlaps the target" in guest.command(f"mkfs {target}")
        guest.command("mkfs virtio-blkp2", b"Type yes: ")
        assert b"mkfs: FAT16 format complete" in guest.command("yes")
        guest.poweroff()
    with image.open("rb") as result, volume.open("rb") as original:
        assert result.read(SECTOR) == mbr
        result.seek(2048 * SECTOR)
        assert result.read(SECTOR) == original.read(SECTOR)
        result.seek(sibling_start * SECTOR)
        boot_sector = result.read(SECTOR)
        assert boot_sector[54:62] == b"FAT16   "
        assert struct.unpack_from("<I", boot_sector, 28)[0] == sibling_start
    print("PASS mounted FAT16: parent and mounted partition refused, sibling formatted without changing MBR")


def request_error(iso, directory, iotype, expected, *, delay=False):
    target = disk(directory / "target.img")
    other = disk(directory / "other.img")
    before_other = sha(other)
    config = directory / "failure.conf"
    event = "pwritev" if iotype == "write" else "flush_to_disk"
    rule = f'[inject-error]\nevent = "{event}"\niotype = "{iotype}"\nerrno = "5"\n'
    if delay:
        rule += 'delay-ns = "4000000000"\n'
    config.write_text(rule)
    drives = drive(target, "target", f"blkdebug:{config}:{target}") + drive(other, "other")
    devices = transport("virtio")[1] + ["-device", "virtio-blk-pci,drive=other"]
    with Guest(iso, drives, devices) as guest:
        guest.ready()
        guest.command("mkfs virtio-blk", b"Type yes: ")
        response = guest.command("yes")
        assert expected in response and b"format complete" not in response, response
        if delay:
            assert b"[VIRTIO-BLK] request timed out" in response, response
        guest.poweroff()
    assert sha(other) == before_other
    print(f"PASS injected {iotype} {'timeout' if delay else 'error'}: {expected.decode()}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--iso", type=Path, default=Path("kernel.iso"))
    parser.add_argument("--case", choices=["all", "virtio", "ahci", "nvme", "usb", "mounted", "errors", "timeout"], default="all")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="zirconium-disks-") as path:
        directory = Path(path)
        for profile in ("virtio", "ahci", "nvme", "usb"):
            if args.case in (profile, "all"):
                selection(args.iso, directory, profile)
        if args.case in ("mounted", "all"):
            mounted_partition(args.iso, directory)
        if args.case in ("errors", "all"):
            request_error(args.iso, directory, "write", b"mkfs: write failed or timed out")
            request_error(args.iso, directory, "flush", b"mkfs: cache flush failed or timed out")
        if args.case == "timeout":
            request_error(args.iso, directory, "write", b"mkfs: write failed or timed out", delay=True)


if __name__ == "__main__":
    main()
