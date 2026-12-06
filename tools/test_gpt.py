#!/usr/bin/env python3
"""Exercise GPT replacement and live partition discovery on QEMU images."""
import argparse
from pathlib import Path
import struct
import subprocess
import tempfile

from test_disk_safety import Guest, SECTOR, disk, drive, sha

ROOT = Path(__file__).resolve().parents[1]
SIZE = 64 * 1024 * 1024
ESP_FIRST = 2048
ESP_LAST = SIZE // SECTOR - 34
DATA = b"partition payload stays in place"


def test(iso, directory):
    target = directory / "target.img"
    other = disk(directory / "other.img")
    other_hash = sha(other)
    mbr = bytearray(SECTOR)
    for i, first in enumerate((2048, 8192)):
        struct.pack_into("<B3xB3xII", mbr, 446 + i * 16, 0, 0x83, first, 1024)
    mbr[-2:] = b"\x55\xaa"
    with target.open("wb") as image:
        image.truncate(SIZE)
        image.write(mbr)
        image.seek(8192 * SECTOR)
        image.write(DATA)
    before = sha(target)

    with Guest(iso, drive(target, "target") + drive(other, "other"),
               ["-device", "virtio-blk-pci,drive=target",
                "-device", "virtio-blk-pci,drive=other"]) as guest:
        guest.ready()
        listing = guest.command("lsblk")
        assert b"virtio-blkp1  part/" in listing and b"virtio-blkp2  part/" in listing, listing
        assert b"select a whole disk" in guest.command("mkgpt virtio-blkp1")
        prompt = guest.command("mkgpt virtio-blk", b"Type yes: ")
        assert f"virtio-blk ({SIZE} bytes)".encode() in prompt, prompt
        assert b"mkgpt: cancelled" in guest.command("YES")
        assert sha(target) == before

        for _ in range(10):  # Exceed both registry limits to catch leaked stale entries.
            guest.command("mkgpt virtio-blk", b"Type yes: ")
            output = guest.command("yes")
            assert b"mkgpt: EFI System Partition ready: virtio-blkp1" in output, output
            listing = guest.command("lsblk")
            count = (ESP_LAST - ESP_FIRST + 1) * SECTOR
            assert f"virtio-blkp1  part/virtio-blk  {count}  no  rw".encode() in listing, listing
            assert b"virtio-blkp2" not in listing and b"virtio-blk1  disk" in listing, listing
        guest.poweroff()

    assert sha(other) == other_hash
    with target.open("rb") as image:
        image.seek(8192 * SECTOR)
        assert image.read(len(DATA)) == DATA
    print("[OK] selected image only, partition data retained, live rescan after 10 rewrites")

    validation = subprocess.run(["sgdisk", "-v", target], check=True, capture_output=True, text=True)
    print(validation.stdout.strip())
    assert "No problems found" in validation.stdout, validation.stderr
    info = subprocess.check_output(["sgdisk", "-i", "1", target], text=True)
    print(info.strip())
    assert "C12A7328-F81F-11D2-BA4B-00A0C93EC93B" in info, info
    assert f"First sector: {ESP_FIRST} " in info and f"Last sector: {ESP_LAST} " in info, info


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--iso", type=Path, default=ROOT / "kernel.iso")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="zirconium-gpt-") as temporary:
        test(args.iso.resolve(), Path(temporary))


if __name__ == "__main__":
    main()
