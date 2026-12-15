#!/usr/bin/env python3
"""Install from a production ISO, then boot only the resulting temporary disk."""
import argparse
import json
import socket
import struct
import subprocess
import time
from pathlib import Path
import shutil
import tempfile

from test_partitions import SGDISK, verify
from test_disk_safety import PROMPT, Guest, disk, drive, sha, transport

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
    assert b"[VFS] Mounted ext4 at /mnt/system" in log, log[-1600:]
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
    check_root(target, directory)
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


def coexistence_disk(target, directory, free_space):
    with target.open("wb") as f:
        f.truncate(3 * SIZE)
    subprocess.run([SGDISK, "-o", "-n", "1:2048:133119", "-t", "1:ef00",
                    "-n", "2:133120:231423", "-t", "2:0700",
                    *([] if free_space else ["-n", "3:231424:362495", "-t", "3:0700"]), target], check=True)
    # A foreign boot manager with an opt-in entry configured before installation.
    cfg = directory / "foreign.cfg"
    cfg.write_text("""serial --unit=0 --speed=115200
terminal_output serial
insmod part_gpt
insmod fat
echo FOREIGN-LOADER-OK
set timeout=0
search --no-floppy --file --set=root /EFI/ZIRCONIUM/grub.cfg
source /EFI/ZIRCONIUM/grub.cfg
""")
    boot = directory / "EFI" / "BOOT"
    boot.mkdir(parents=True)
    subprocess.run(["grub-mkstandalone", "-O", "x86_64-efi", "--locales=", "--fonts=",
                    "-o", boot / "BOOTX64.EFI", f"boot/grub/grub.cfg={cfg}"], check=True)
    esp = directory / "foreign.img"
    with esp.open("wb") as f:
        f.truncate(SIZE)
    subprocess.run(["mkfs.fat", "-F32", esp], check=True)
    subprocess.run(["mcopy", "-s", "-i", esp, directory / "EFI", "::"], check=True)
    with target.open("r+b") as f, esp.open("rb") as src:
        f.seek(2048 * 512)
        shutil.copyfileobj(src, f)
        f.seek(231424 * 512 - 1)
        f.write(b"X")
        if free_space:
            f.write(b"stale unallocated data")
            f.seek((231424 + (70 if free_space else 64) * 2048) * 512)
            f.write(b"outside")


def preserved(target, free_space):
    import hashlib
    with target.open("rb") as f:
        pmbr = f.read(512)
        f.seek(1024)
        entries = f.read(128 * 128)
        f.seek(2048 * 512)
        siblings = hashlib.sha256(f.read((231424 - 2048) * 512)).digest()
        f.seek((231424 + (70 if free_space else 64) * 2048) * 512)
        # p3 retains the selected GUID, start, attributes and name. The
        # end moves to make room for p4 inside the original range.
        kept = b"" if free_space else entries[272:296] + entries[304:384]
        return (pmbr, entries[:256], kept, entries[512:], siblings, f.read(7))


def check_root(target, directory, slot=2, free_space=False):
    with target.open("rb") as f:
        f.seek(1024 + (slot - 2) * 128)
        esp = f.read(128)
        root = f.read(128)
        assert root[:16].hex() == "af3dc60f838472478e793d69d8477de4"
        start, end = struct.unpack_from("<QQ", root, 32)
        assert start == struct.unpack_from("<Q", esp, 40)[0] + 1
        assert end == (231424 + (70 if free_space else 64) * 2048 - 1 if slot == 4 else SIZE // 512 - 34)
        f.seek(start * 512)
        volume = directory / "system.ext4"
        volume.write_bytes(f.read((end - start + 1) * 512))
    with volume.open("rb") as f:
        f.seek(1024 + 104)
        assert f.read(16) == root[16:32]
    subprocess.run(["e2fsck", "-fn", volume], check=True)
    assert b"Zirconium" in subprocess.check_output(["debugfs", "-R", "cat /etc/os-release", volume])
    return volume


def graphical(args, directory):
    target = directory / "gui.img"
    if args.alongside:
        coexistence_disk(target, directory, args.free_space)
        original = preserved(target, args.free_space)
    else:
        with target.open("wb") as f:
            f.truncate(SIZE)
        subprocess.run([SGDISK, "-o", "-n", "1:2048:75775", "-n", "2:75776:126975", target],
                       check=True, stdout=subprocess.DEVNULL)
        # Reproduce an auto-mounted GPT FAT32 partition on the erase target.
        old = directory / "old-fat.img"
        with old.open("wb") as f:
            f.truncate(36 * 1024 * 1024)
        subprocess.run(["mkfs.fat", "-F32", old], check=True)
        with target.open("r+b") as f, old.open("rb") as src:
            f.seek(2048 * 512)
            shutil.copyfileobj(src, f)
    verify(target)
    other = disk(directory / "other.img")
    before = sha(target), sha(other)
    monitor = directory / "monitor"
    devices = transport("virtio")[1]
    extra = ["-device", "virtio-blk-pci,drive=other",
             "-qmp", f"unix:{monitor},server=on,wait=off"]
    with Guest(args.iso, drive(target, "target") + drive(other, "other"),
               devices + extra + firmware(args, directory), timeout=120) as guest, socket.socket(socket.AF_UNIX) as sock:
        source = modules(guest.ready())
        assert b"Usage: install <disk>" in guest.command("install")
        sock.settimeout(10)
        sock.connect(str(monitor))
        stream = sock.makefile("rb")
        assert "QMP" in json.loads(stream.readline())

        def call(cmd, **kw):
            sock.sendall(json.dumps(dict(execute=cmd, arguments=kw)).encode() + b"\n")
            while True:
                result = json.loads(stream.readline())
                if "event" not in result:
                    assert "return" in result, result
                    return result["return"]

        def keys(*names):
            for key in names:
                call("human-monitor-command", **{"command-line": f"sendkey {key} 35"})
                time.sleep(.18)

        def screen(label):
            time.sleep(.4)
            path = directory / f"{label}.ppm"
            call("screendump", filename=str(path))
            if args.capture:
                args.capture.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(path, args.capture / path.name)
            return path.read_bytes()

        call("qmp_capabilities")
        keys(*"install", "ret")
        time.sleep(.6)
        assert bytes.fromhex("30575b") * 100 in screen("choose")
        if args.alongside:
            keys("p", "ret")
            screen("protected")
            keys("down", "ret", "ret", *"virtio", "minus", *"blkp2", "ret")
            screen("nonempty")
            guest.read_until(b"PartitionNotEmpty")
            assert (sha(target), sha(other)) == before
            keys("ret", "p", "down", "down")
            if args.free_space:
                keys("s", *"999", "ret")
                screen("oversize")
                keys("esc", "s", *"70", "ret")
                screen("sized")
            keys("ret")
            screen("review")
            if args.free_space:
                keys("ret", "esc")
                assert (sha(target), sha(other)) == before
            keys("ret", *"virtio", "minus", *"blkp3", "ret")
            screen("writing")
        else:
            # Click the second disk (the first row starts at y=160).
            for cmd in ("mouse_move 40 98", "mouse_move 0 98", "mouse_button 1", "mouse_button 0"):
                call("human-monitor-command", **{"command-line": cmd})
                time.sleep(.2)
            keys("ret")
            assert bytes.fromhex("b2a2ff") * 100 not in screen("small")
            keys("up", "ret")
            layout = screen("review")
            assert bytes.fromhex("b2a2ff") * 100 in layout
            assert bytes.fromhex("ffbf81") * 100 in layout
            keys("ret", *"wrong", "ret")
            assert bytes.fromhex("74dfc5") * 440 in screen("confirm")
            keys("esc")
            assert (sha(target), sha(other)) == before
            keys("ret", *"virtio", "minus", *"blk", "ret")
        output = guest.read_until(b"[INSTALL-GUI] SHA-256 verified. Installation complete.")
        if not args.alongside:
            assert b"[INSTALL-GUI] Unmounted idle FAT32 for review." in output
        stages = [b"Write and verify GPT", b"Format EFI", b"Copy system", b"Verify installed"]
        assert [output.index(x) for x in stages] == sorted(output.index(x) for x in stages)
        assert bytes.fromhex("74dfc5") * 512 in screen("complete")
        keys("esc")
        guest.read_until(PROMPT)
        guest.poweroff()
    assert sha(other) == before[1]
    verify(target)
    with target.open("rb") as f:
        f.seek(1024)
        entry = f.read(128)
        assert entry[:16].hex() == "28732ac11ff8d211ba4b00a0c93ec93b"
        first, last = struct.unpack_from("<QQ", entry, 32)
        if args.alongside:
            assert preserved(target, args.free_space) == original
            f.seek(1024 + 256)
            entry = f.read(128)
            assert entry[:16].hex() == "28732ac11ff8d211ba4b00a0c93ec93b"
            first, last = struct.unpack_from("<QQ", entry, 32)
            assert (first, last) == (231424, 231424 + 40 * 2048 - 1)
        else:
            assert first == 2048 and last == 41 * 2048 - 1
        f.seek(first * 512)
        esp = directory / "esp.img"
        esp.write_bytes(f.read((last - first + 1) * 512))
    subprocess.run(["fsck.fat", "-n", esp], check=True)
    with Guest(None, drive(target, "target"), devices + firmware(args, directory), timeout=60) as guest:
        log = first_boot(guest)
        if args.alongside:
            assert b"FOREIGN-LOADER-OK" in log
        assert modules(log)[:2] == source[:2]
        guest.poweroff()
    check_root(target, directory, 4 if args.alongside else 2, args.free_space)
    if args.alongside:
        assert preserved(target, args.free_space) == original
        verify(target)
        print("[OK] Dedicated ESP, nonempty refusal, unchanged siblings, GRUB -> Zirconium")
        return
    print("[OK] GUI install: cancel, disk selection, GPT, FAT32, SHA-256, disk-only boot")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--iso", type=Path, default=ROOT / "kernel.iso")
    parser.add_argument("--ovmf-code", type=Path, required=True)
    parser.add_argument("--ovmf-vars", type=Path, required=True)
    parser.add_argument("--profile", choices=("virtio", "ahci", "nvme", "usb", "all"), default="virtio")
    parser.add_argument("--free-space", action="store_true", help="create a dedicated ESP in unallocated space")
    parser.add_argument("--alongside", action="store_true")
    parser.add_argument("--gui", action="store_true", help="exercise graphical install only")
    parser.add_argument("--capture", type=Path)
    parser.add_argument("--errors", action="store_true", help="also test BIOS refusal and a GPT flush failure")
    args = parser.parse_args()
    if args.free_space:
        args.alongside = True
    if args.gui or args.alongside:
        with tempfile.TemporaryDirectory(prefix="zirconium-gui-install-") as tmp:
            graphical(args, Path(tmp))
        return
    if args.errors:
        with tempfile.TemporaryDirectory(prefix="zirconium-install-errors-") as tmp:
            failure_cases(args, Path(tmp))
    for profile in (("virtio", "ahci", "nvme", "usb") if args.profile == "all" else (args.profile,)):
        with tempfile.TemporaryDirectory(prefix="zirconium-install-") as tmp:
            test(args, Path(tmp), profile)


if __name__ == "__main__":
    main()
