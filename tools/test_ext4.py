#!/usr/bin/env python3
"""Sparse 20 TiB GPT/ext4 test. Use a host filesystem with sparse file and SEEK_DATA support."""
import argparse
import errno
import hashlib
import os
from pathlib import Path
import subprocess
import tempfile

from test_disk_safety import Guest, drive, transport
from test_partitions import SGDISK, verify

SIZE = 20 << 40
START = 1 << 20
HIGH = 4_500_000_000
PAYLOAD = b"EXT4-HIGH-LBA\n"


def sparse_digest(path, dest=None):
    digest = hashlib.sha256()
    with path.open("rb", buffering=0) as f:
        pos = 0
        while pos < path.stat().st_size:
            try:
                pos = f.seek(pos, os.SEEK_DATA)
            except OSError as exc:
                if exc.errno == errno.ENXIO:
                    break
                raise
            end = f.seek(pos, os.SEEK_HOLE)
            if end - pos > 512 << 20:
                raise RuntimeError("host filesystem does not expose sparse extents")
            f.seek(pos)
            digest.update(pos.to_bytes(8, "little"))
            if dest:
                dest.seek(START + pos)
            while f.tell() < end:
                chunk = f.read(min(1 << 20, end - f.tell()))
                assert chunk
                digest.update(chunk)
                if dest:
                    dest.write(chunk)
            pos = end
    return digest.digest()


def fixture(folder):
    volume = folder / "volume"
    image = folder / "disk"
    tree = folder / "tree"
    (tree / "data").mkdir(parents=True)
    (tree / "data/hello").write_bytes(PAYLOAD)
    with volume.open("wb") as f:
        f.truncate(SIZE)
    subprocess.run(["mkfs.ext4", "-F", "-q", "-b", "4096", "-N", "1048576",
                    "-O", "sparse_super2", "-E", "lazy_itable_init=1,lazy_journal_init=1",
                    "-d", tree, volume], check=True)
    # Move the test file past the 32-bit block limit. Repair the allocation
    # bitmaps on this disposable fixture, then verify it independently.
    subprocess.run(["debugfs", "-w", volume], input=f"eo /data/hello\nset_bmap 0 {HIGH}\nec\n",
                   text=True, check=True, stdout=subprocess.DEVNULL)
    with volume.open("r+b") as f:
        f.seek(HIGH * 4096)
        f.write(PAYLOAD)
    result = subprocess.run(["e2fsck", "-fy", "-E", "nodiscard", volume], stdout=subprocess.DEVNULL)
    assert result.returncode in (0, 1)
    subprocess.run(["e2fsck", "-fn", volume], check=True)
    assert subprocess.check_output(["debugfs", "-R", "bmap /data/hello 0", volume]).strip() == str(HIGH).encode()
    with image.open("wb") as f:
        f.truncate(SIZE + START * 2)
    subprocess.run([SGDISK, "-o", "-n", f"1:2048:{(SIZE+START)//512-1}", "-t", "1:8300", image], check=True)
    with image.open("r+b") as f:
        sparse_digest(volume, f)
    verify(image)
    return image


def test(iso, image, profile):
    disk, devices = transport(profile)
    name = disk + "p1"
    before = sparse_digest(image)
    with Guest(iso, drive(image, "target"), devices, timeout=45) as guest:
        guest.ready()
        assert f"{name}  part/{disk}  {SIZE}".encode() in guest.command("lsblk")
        result = guest.command(f"mount ext4 {name}")
        assert f"ext4 read-only at /mnt/ext4, bytes={SIZE}".encode() in result, result
        assert b"hello" in guest.command("ls /mnt/ext4/data")
        path = "/mnt/ext4/data/hello"
        assert PAYLOAD in guest.command(f"cat {path}")
        guest.command(f"cp {path} /tmp/copy")
        assert PAYLOAD in guest.command("cat /tmp/copy")
        assert b"OpenOutput" in guest.command(f"echo changed > {path}")
        guest.command(f"rm {path}")
        assert PAYLOAD in guest.command(f"cat {path}")
        assert b"mounted filesystem" in guest.command(f"mkgpt {disk}")
        guest.poweroff()
    assert sparse_digest(image) == before
    print(f"[OK] {profile} 20 TiB GPT/ext4, high extent, copy, unchanged disk")


def small_volumes(iso, folder):
    tree = folder / "small-tree"
    tree.mkdir()
    # Six separated extents force a second level in the extent tree.
    with (tree / "sparse").open("wb") as f:
        for n in range(6):
            f.seek(n * 8192)
            f.write(f"EXTENT-{n}\n".encode())
    for bs in (1024, 2048):
        image = folder / f"small-{bs}"
        with image.open("wb") as f:
            f.truncate(64 << 20)
        subprocess.run(["mkfs.ext4", "-q", "-F", "-b", str(bs), "-O", "^64bit",
                        "-d", tree, image], check=True)
        name, devices = transport("virtio")
        with Guest(iso, drive(image, "target"), devices, timeout=45) as guest:
            guest.ready()
            result = guest.command(f"mount ext4 {name}")
            assert b"ext4 read-only" in result, result
            content = guest.command("cat /mnt/ext4/sparse")
            for n in range(6):
                assert f"EXTENT-{n}".encode() in content, content[-400:]
            guest.poweroff()
        print(f"[OK] {bs} byte blocks, 32-bit descriptors, sparse extent tree")
    # Corrupt only the stored superblock checksum on this disposable image.
    with image.open("r+b") as f:
        f.seek(2047)
        value = f.read(1)[0]
        f.seek(2047)
        f.write(bytes([value ^ 1]))
    with Guest(iso, drive(image, "target"), devices) as guest:
        guest.ready()
        result = guest.command(f"mount ext4 {name}")
        assert b"SuperChecksum" in result, result
        guest.poweroff()
    print("[OK] corrupt superblock refused")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--iso", type=Path, default=Path("kernel.iso"))
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="zirconium-ext4-") as tmp:
        small_volumes(args.iso, Path(tmp))
        target = fixture(Path(tmp))
        for profile in ("ahci", "virtio", "nvme"):
            test(args.iso, target, profile)
