"""NVMe namespaces, persisted data, queue wrap and flush failure in QEMU."""
from pathlib import Path
import re
import subprocess
import tempfile

from test_disk_safety import Guest, disk, drive, sha, transport

ROOT = Path(__file__).resolve().parents[1]
ISO = ROOT / "kernel.iso"


def round_trip(folder):
    source = folder / "source.bin"
    source.write_bytes(bytes(range(251)) * 521)
    image = folder / "data.img"
    with image.open("wb") as f:
        f.truncate(64 << 20)
    subprocess.run(["mformat", "-i", image, "-c", "8", "::"], check=True)
    subprocess.run(["mcopy", "-i", image, source, "::source.bin"], check=True)
    other = disk(folder / "other.img")
    four_k = disk(folder / "4k.img")
    before = sha(other), sha(four_k)
    drives = drive(image, "target") + drive(other, "other") + drive(four_k, "large")
    devices = [
        "-device", "nvme,id=ctrl,serial=ZIRCONIUM15,mdts=1",
        "-device", "nvme-ns,bus=ctrl,nsid=2,drive=large,logical_block_size=4096,physical_block_size=4096",
        "-device", "nvme-ns,bus=ctrl,nsid=4,drive=target",
        "-device", "nvme-ns,bus=ctrl,nsid=7,drive=other",
    ]
    for src, dst in (("source", "copy"), ("copy", "reboot")):
        with Guest(ISO, drives, devices, timeout=45) as guest:
            boot = guest.ready()
            listing = guest.command("lsblk")
            assert b"nvme0n4  disk  67108864" in listing, (boot[-1200:], listing)
            assert b"nvme0n7  disk  16777216" in listing, listing
            assert b"nvme0n2" not in listing and b"unsupported LBA format" in boot, listing
            out = guest.command(f"cp /mnt/disk/{src}.bin /mnt/disk/{dst}.bin")
            for op in (b"read", b"write"):
                assert re.search(rb"\[DMA\] " + op + rb" sectors=8 mode=msix irqs=[1-9]", boot + out), out
            guest.poweroff()
        result = folder / (dst + ".bin")
        subprocess.run(["mcopy", "-i", image, f"::{dst}.bin", result], check=True)
        assert sha(result) == sha(source)
        assert (sha(other), sha(four_k)) == before
        print(f"[PASS] nvme0n4 {src} -> {dst}, MSI-X, SHA-256 {sha(result)}")
    print("[PASS] lsblk, sparse namespace IDs, 4K skipped, other disks unchanged")


def flush_failure(folder):
    target = disk(folder / "flush.img")
    rule = folder / "flush.conf"
    rule.write_text('[inject-error]\nevent = "flush_to_disk"\niotype = "flush"\nerrno = "5"\n')
    name, devices = transport("nvme")
    with Guest(ISO, drive(target, "target", f"blkdebug:{rule}:{target}"), devices) as guest:
        guest.ready()
        guest.command(f"mkfs {name}", b"Type yes: ")
        out = guest.command("yes")
        assert b"cache flush failed" in out and b"format complete" not in out, out
        guest.poweroff()
    print("[PASS] NVMe flush error propagated to mkfs")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        round_trip(Path(tmp))
        flush_failure(Path(tmp))
