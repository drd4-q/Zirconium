"""Check DMA command sizes, interrupt delivery and a non-aligned FAT16 copy."""
from pathlib import Path
import re
import subprocess
import tempfile

from test_disk_safety import Guest, drive, transport

ROOT = Path(__file__).resolve().parents[1]


def check(directory, profile):
    img = directory / (profile + ".img")
    src = directory / "source.bin"
    dst = directory / (profile + ".bin")
    src.write_bytes(bytes(range(251)) * 269)
    with img.open("wb") as f:
        f.truncate(64 << 20)
    subprocess.run(["mformat", "-i", img, "-c", "8", "::"], check=True)
    subprocess.run(["mcopy", "-i", img, src, "::source.bin"], check=True)
    if profile == "poll":
        devices = ["-device", "virtio-blk-pci,drive=target,vectors=0"]
    else:
        devices = transport(profile)[1]
    devices += ["-smp", "4", "-vga", "std", "-global", "VGA.vgamem_mb=64"]
    with Guest(ROOT / "kernel.iso", drive(img, "target"), devices, timeout=30) as guest:
        log = guest.ready()
        log += guest.command("cp /mnt/disk/source.bin /mnt/disk/copy.bin")
        guest.poweroff()
    print(profile, [line for line in log.splitlines() if b"[DMA]" in line or b"MTRR" in line])
    assert b"[MTRR] framebuffer WC bytes=67108864 " in log, log[-1300:]
    assert b"[SMP] AP CPU 3 online" in log, log[-1300:]
    mode = {"virtio": b"msix", "ahci": b"msi", "poll": b"poll"}[profile]
    counter = rb"0" if profile == "poll" else rb"[1-9]"
    for op in (b"read", b"write"):
        assert re.search(rb"\[DMA\] " + op + rb" sectors=8 mode=" + mode + rb" irqs=" + counter, log), log[-1300:]
    subprocess.run(["mcopy", "-i", img, "::copy.bin", dst], check=True)
    assert src.read_bytes() == dst.read_bytes()
    print(f"[PASS] {profile} 8 sectors per command, {dst.stat().st_size} bytes verified")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        for name in ("virtio", "ahci", "poll"):
            check(Path(tmp), name)
