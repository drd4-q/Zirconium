#!/usr/bin/env python3
"""Format temporary QEMU images in Zirconium and check them with FAT host tools."""
import argparse
import hashlib
from pathlib import Path
import struct
import subprocess
import tempfile

from test_disk_safety import Guest, SECTOR, drive

ROOT = Path(__file__).resolve().parents[1]
SIZE = 64 * 1024 * 1024
START = 2048
DEVICE = "virtio-blk1"
DEVICES = ["-device", "virtio-blk-pci,drive=source",
           "-device", "virtio-blk-pci,drive=target"]


def host(*args):
    result = subprocess.run(args, capture_output=True)
    assert result.returncode == 0, (args, result.stderr.decode(errors="replace"))
    return result.stdout


def make_source(directory):
    source = directory / "source.img"
    efi = directory / "BOOTX64.EFI"
    # Extract the real loader embedded in the repository's existing ISO boot image.
    host("mcopy", "-i", ROOT / "limine/limine-uefi-cd.bin", "::/EFI/BOOT/BOOTX64.EFI", efi)
    with source.open("wb") as image:
        image.truncate(16 * 1024 * 1024)
    host("mkfs.fat", "-F", "16", source)
    host("mcopy", "-i", source, ROOT / "limine.conf", "::/LIMINE.CFG")
    host("mcopy", "-i", source, efi, "::/BOOTX64.EFI")
    return source, efi.read_bytes()


def make_target(path, partitioned):
    if not partitioned:
        with path.open("wb") as image:
            image.truncate(SIZE)
        return b""
    mbr = bytearray(SECTOR)
    struct.pack_into("<B3xB3xII", mbr, 446, 0, 0x0C, START, SIZE // SECTOR)
    mbr[-2:] = b"\x55\xaa"
    with path.open("wb") as image:
        image.truncate(SIZE + 2 * START * SECTOR)
        image.write(mbr)
        image.seek(START * SECTOR + SIZE)
        image.write(b"outside the selected partition")
    return bytes(mbr)


def clean_command(guest, line):
    result = guest.command(line)
    assert not any(word in result for word in (b"Failed", b"No such", b"cannot", b"Not a directory")), result
    return result


def exercise(iso, directory, source, efi, partitioned):
    target = directory / ("partition.img" if partitioned else "disk.img")
    mbr = make_target(target, partitioned)
    part_offset = START * SECTOR if partitioned else 0
    device = DEVICE + ("p1" if partitioned else "")
    drives = drive(source, "source") + drive(target, "target")
    with Guest(iso, drives, DEVICES) as guest:
        guest.ready()
        assert f"{device}  ".encode() in guest.command("lsblk")
        response = guest.command(f"mkfs {device} fat32", b"Type yes: ")
        assert f"Format {device} as FAT32 ({SIZE} bytes)".encode() in response, response
        response = guest.command("yes")
        assert b"mkfs: FAT32 format complete" in response, response
        guest.poweroff()
    print(f"[OK] mkfs {device} fat32 ({SIZE} bytes)", flush=True)

    crossing = "release-report-with-a-long-name-that-exceeds-the-old-sixty-four-byte-limit.txt"
    colliding = "release-report-with-another-name.txt"
    payload = b"cross-cluster-content"
    with Guest(iso, drives, DEVICES) as guest:
        boot = guest.ready()
        assert b"[FAT32] Mounted at /log" in boot, boot[-4000:]
        assert b"mounted filesystem overlaps" in guest.command(f"mkfs {DEVICE} fat32")
        assert b"mounted filesystem overlaps" in guest.command(f"mkfs {device} fat32")
        clean_command(guest, "mkdir /log/EFI")
        clean_command(guest, "mkdir /log/EFI/BOOT")
        clean_command(guest, "cat /log/EFI/BOOT")  # Plain read-only vfs.open on a subdirectory.
        clean_command(guest, "cd /log/EFI/BOOT")
        clean_command(guest, "cd /")
        clean_command(guest, "cp /mnt/disk/LIMINE.CFG /log/limine.conf")
        clean_command(guest, "cp /mnt/disk/BOOTX64.EFI /log/EFI/BOOT/BOOTX64.EFI")

        # Two dots plus 13 short names put the first LFN entry in slot 15.
        clean_command(guest, "mkdir /log/LongDirectoryName")
        clean_command(guest, "cd /log/LongDirectoryName")
        for i in range(13):
            clean_command(guest, f"touch SLOT{i:02}")
        clean_command(guest, f"write {crossing} {payload.decode()}")
        clean_command(guest, f"write {colliding} another-file")
        assert payload in clean_command(guest, f"cat {crossing.upper()}")
        assert payload in clean_command(guest, "cat RELEAS~1.TXT")
        listing = clean_command(guest, "ls")
        assert crossing.encode() in listing and colliding.encode() in listing, listing
        clean_command(guest, "rm RELEAS~2.TXT")
        assert b"No such file" in guest.command(f"cat {colliding}")
        guest.poweroff()
    print("[OK] subdirectory open, LFN across clusters, alias collision and deletion", flush=True)

    with target.open("rb") as image:
        if partitioned:
            assert image.read(SECTOR) == mbr
            image.seek(part_offset + SIZE)
            assert image.read(len(b"outside the selected partition")) == b"outside the selected partition"
        image.seek(part_offset)
        boot = image.read(SECTOR)
        assert struct.unpack_from("<I", boot, 28)[0] == part_offset // SECTOR
        image.seek(part_offset + 6 * SECTOR)
        assert image.read(SECTOR) == boot
        image.seek(part_offset)
        volume = directory / "volume.img"
        volume.write_bytes(image.read(SIZE))

    fsck = subprocess.run(["fsck.fat", "-n", volume], capture_output=True, text=True)
    print(fsck.stdout, end="", flush=True)
    assert fsck.returncode == 0, fsck.stderr
    for name, expected in (
        ("limine.conf", (ROOT / "limine.conf").read_bytes()),
        ("EFI/BOOT/BOOTX64.EFI", efi),
        (f"LongDirectoryName/{crossing}", payload),
    ):
        output = directory / "extracted"
        output.unlink(missing_ok=True)
        host("mcopy", "-i", volume, f"::/{name}", output)
        assert output.read_bytes() == expected, name
        print(f"[OK] mtools {name} sha256={hashlib.sha256(expected).hexdigest()}", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--iso", type=Path, default=ROOT / "kernel.iso")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="zirconium-fat32-") as temporary:
        directory = Path(temporary)
        source, efi = make_source(directory)
        for partitioned in (False, True):
            exercise(args.iso.resolve(), directory, source, efi, partitioned)


if __name__ == "__main__":
    main()
