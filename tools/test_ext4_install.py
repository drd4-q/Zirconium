#!/usr/bin/env python3
"""Install, boot and independently verify a sparse 10 TiB Zirconium disk."""
import argparse
import errno
import os
from pathlib import Path
import struct
import subprocess
import tempfile

from test_disk_safety import Guest, drive, transport
from test_install import firmware, first_boot, verify

SIZE = 10 << 40


def extract(image, output):
    with image.open("rb", buffering=0) as f, output.open("wb") as out:
        f.seek(1024 + 128 + 32)
        start, last = struct.unpack("<QQ", f.read(16))
        assert start == 65 * 2048 and last == SIZE // 512 - 34
        base = start * 512
        limit = (last + 1) * 512
        out.truncate(limit - base)
        pos = base
        while pos < limit:
            try:
                pos = f.seek(pos, os.SEEK_DATA)
            except OSError as exc:
                if exc.errno == errno.ENXIO:
                    break
                raise
            if pos >= limit:
                break
            end = min(f.seek(pos, os.SEEK_HOLE), limit)
            assert end - pos < 512 << 20, "requires sparse file support"
            out.seek(pos - base)
            f.seek(pos)
            out.write(f.read(end - pos))
            pos = end


def test(args, directory):
    image = directory / "large.img"
    with image.open("wb") as f:
        f.truncate(SIZE)
    name, devices = transport("virtio")

    def boot(iso=None):
        return Guest(iso, drive(image, "target"), devices + firmware(args, directory), timeout=150)

    with boot(args.iso) as g:
        g.ready()
        g.command(f"install {name}", b"Type yes: ")
        log = g.command("yes")
        assert b"UEFI installation complete" in log, log[-1000:]
        g.poweroff()
    verify(image)
    print("[OK] 10 TiB GPT install")
    with boot() as g:
        first_boot(g)
        summary = g.command("df")
        assert f"ext4 /mnt/system  total MiB: {(SIZE >> 20) - 66}".encode() in summary, summary
        g.command("mkdir /home/test")
        g.command("write /home/test/note large")
        g.command("append /home/test/note -disk")
        assert b"Copied " in g.command("cp /bin/user_test /home/copy")
        assert b"No such file" not in g.command("rm /home/copy")
        assert b"No such file" in g.command("cat /home/copy")
        g.poweroff()
    with boot() as g:
        g.ready()
        log = g.command("cat /home/test/note")
        assert b"large-disk" in log, log
        g.poweroff()
    root = directory / "system.ext4"
    extract(image, root)
    subprocess.run(["e2fsck", "-fn", root], check=True)
    assert b"large-disk" in subprocess.check_output(["debugfs", "-R", "cat /home/test/note", root])
    assert b"copy" not in subprocess.check_output(["debugfs", "-R", "ls /home", root])
    print("[OK] ext4 on 10 TiB, create, append, unlink, reboot, e2fsck")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--iso", type=Path, default=Path("kernel.iso"))
    parser.add_argument("--ovmf-code", type=Path, required=True)
    parser.add_argument("--ovmf-vars", type=Path, required=True)
    with tempfile.TemporaryDirectory(prefix="zirconium-10t-") as tmp:
        test(parser.parse_args(), Path(tmp))
