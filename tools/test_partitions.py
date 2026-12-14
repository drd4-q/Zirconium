#!/usr/bin/env python3
"""Host-only 16.1 checks. Run the actual Zig planner on disposable fixtures."""
import hashlib
import os
from pathlib import Path
import shutil
import struct
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
SIZE = 128 * 1024 * 1024
SGDISK = os.environ.get("SGDISK", "sgdisk")


def run(*args, cwd=None):
    return subprocess.run(args, cwd=cwd, check=True, text=True, stdout=subprocess.PIPE).stdout


def verify(path):
    result = run(SGDISK, "-v", path)
    if "No problems found" not in result:
        raise AssertionError(result)


def image(folder, name, ranges=()):
    path = folder / (name + ".img")
    with path.open("xb") as f:
        f.truncate(SIZE)
    if ranges:
        args = ["-o"]
        for i, (start, end) in enumerate(ranges, 1):
            args += ["-n", f"{i}:{start}:{end}", "-t", f"{i}:0700",
                     "-c", f"{i}:Fixture {i}", "-A", f"{i}:set:48"]
        run(SGDISK, *args, path)
        verify(path)
    return path


def usb_fixture(folder):
    """MBR + FAT32 with the live boot config, as produced by create_usb.sh."""
    path = image(folder, "live")
    volume = folder / "live.fat"
    with volume.open("xb") as v:
        v.truncate(SIZE - 2048 * 512)
    run("mkfs.fat", "-F", "32", volume)
    run("mcopy", "-i", volume, ROOT / "limine.conf", "::limine.conf")
    run("fsck.fat", "-n", volume)
    with path.open("r+b") as dest, volume.open("rb") as source:
        dest.seek(446)
        dest.write(struct.pack("<B3xB3xII", 0, 0x0c, 2048, SIZE // 512 - 2048))
        dest.seek(510)
        dest.write(b"\x55\xaa")
        dest.seek(2048 * 512)
        shutil.copyfileobj(source, dest)
    return path


def digest(path):
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").digest()


def test(folder):
    image(folder, "blank")
    image(folder, "4k")  # Logical sector size is supplied by the simulated reader.
    mbr = image(folder, "mbr")
    with mbr.open("r+b") as f:
        f.seek(446)
        f.write(struct.pack("<B3xB3xII", 0, 0x83, 2048, 2048))
        f.seek(510)
        f.write(b"\x55\xaa")
    slot = image(folder, "slot128")
    run(SGDISK, "-o", "-n", "128:2048:4095", slot)
    verify(slot)
    image(folder, "one", [(2048, 4095)])
    image(folder, "gap", [(2048, 4095), (8192, 10239)])
    unknown = image(folder, "unknown", [(2048, 4095)])
    with unknown.open("r+b") as f:
        f.seek(2048 * 512 + 3)
        f.write(b"NTFS    ")
        # Plausible sector size and signature but invalid zero cluster size.
        f.write(struct.pack("<HB", 512, 0))
        f.seek(2048 * 512 + 510)
        f.write(b"\x55\xaa")
    ranges = [(2048, 34815), (34816, 165887)]
    ranges += [(i, i + 2047) for i in range(165888, 186368, 2048)]
    many = image(folder, "many", ranges)
    with many.open("r+b") as f:
        for bits, (start, end) in zip((16, 32), ranges):
            volume = folder / f"fat{bits}"
            with volume.open("xb") as v:
                v.truncate((end - start + 1) * 512)
            run("mkfs.fat", "-F", str(bits), "-n", "TEST", volume)
            f.seek(start * 512)
            with volume.open("rb") as v:
                shutil.copyfileobj(v, f)
    hashes = {path: digest(path) for path in folder.glob("*.img")}
    run("zig", "run", "--dep", "plan", f"-Mroot={ROOT}/tools/test_partition_plan.zig",
        f"-Mplan={ROOT}/src/fs/partition_plan.zig", cwd=folder)
    for path, before in hashes.items():
        assert digest(path) == before, path
    print("[OK] queue, identities, guards, CRC, recovery and interruption checks")
    meta = (folder / "metadata.bin").read_bytes()
    assert len(meta) == 66 * 512
    result = folder / "preview.img"
    shutil.copyfile(many, result)
    with result.open("r+b") as f:
        f.seek(1024)
        old = f.read(128 * 128)
        new = meta[512:33 * 512]
        assert old[:12 * 128] == new[:12 * 128] and old[13 * 128:] == new[13 * 128:]
        ids = {new[i * 128 + 16:i * 128 + 32] for i in range(13)}
        assert len(ids) == 13 and bytes(16) not in ids and meta[56:72] not in ids
        assert new[12 * 128:12 * 128 + 16].hex() == "a2a0d0ebe5b9334487c068b6b72699c7"
        f.seek(512)
        f.write(meta[:33 * 512])
        f.seek(SIZE - 33 * 512)
        f.write(meta[33 * 512:])
        for bits, (start, end) in zip((16, 32), ranges):
            f.seek(start * 512)
            volume = folder / f"verify{bits}"
            volume.write_bytes(f.read((end - start + 1) * 512))
            run("fsck.fat", "-n", volume)
    verify(result)
    print("[OK] 12 unchanged entries + 1 new, sgdisk -v, fsck.fat -n FAT16/FAT32")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="zirconium-plan-") as tmp:
        test(Path(tmp))
