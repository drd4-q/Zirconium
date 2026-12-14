"""Exercise ZParted with real PS/2 events and inspect QEMU's framebuffer."""
import argparse
import json
from pathlib import Path
import shutil
import socket
import struct
import zlib
import subprocess
import tempfile
import time

from test_disk_safety import Guest, PROMPT, drive
from test_partitions import digest, image, verify, usb_fixture


def test(folder, iso, capture, case):
    ranges = [(2048, 67583), (196608, 245759)]
    if case == "many":
        ranges = [(2048 + i * 4096, 6143 + i * 4096) for i in range(12)]
    target = usb_fixture(folder) if case == "live" else image(folder, "preview", [] if case == "fresh" else ranges)
    with target.open("r+b") as disk:
        disk.seek(1024)
        entries = disk.read(12 * 128)
        if case == "recover":
            disk.seek(512 + 16)
            disk.write(bytes(4))
    backend = None
    if case in FAULTS:
        _, sector = FAULTS[case]
        config = folder / "inject.conf"
        rule = '[inject-error]\nerrno = "5"\n'
        if sector is None:
            rule += 'event = "flush_to_disk"\niotype = "flush"\n'
        else:
            rule += f'event = "pwritev"\niotype = "write"\nsector = "{sector}"\n'
        if case == "primary-flush":
            rule += 'state = "2"\n[set-state]\nevent = "flush_to_disk"\nstate = "1"\nnew_state = "2"\n'
        config.write_text(rule)
        backend = f"blkdebug:{config}:{target}"
    other = image(folder, "4k")
    before = [digest(target), digest(other)]
    monitor = folder / "monitor"
    devices = ["-device", "virtio-blk-pci,drive=target",
               "-device", "nvme,id=ctrl,serial=ZPARTED",
               "-device", "nvme-ns,bus=ctrl,nsid=2,drive=large,logical_block_size=4096,physical_block_size=4096",
               "-qmp", f"unix:{monitor},server=on,wait=off"]
    drives = drive(target, "target", backend) + drive(other, "large")
    if case == "live":
        # Keep the automatic kernel log off the tested FAT32 partition.
        log = image(folder, "log")
        subprocess.run(["mkfs.fat", "-F", "32", "-n", "ZLOG", log], check=True)
        drives += drive(log, "log")
        devices += ["-device", "virtio-blk-pci,drive=log"]
    with Guest(iso, drives, devices) as guest, \
            socket.socket(socket.AF_UNIX) as sock:
        guest.ready()
        sock.settimeout(5)
        sock.connect(str(monitor))
        stream = sock.makefile("rb")
        assert "QMP" in json.loads(stream.readline())

        def call(cmd, **args):
            sock.sendall(json.dumps(dict(execute=cmd, arguments=args)).encode() + b"\n")
            while True:
                response = json.loads(stream.readline())
                if "event" not in response:
                    assert "return" in response, response
                    break

        def keys(*names):
            for name in names:
                call("human-monitor-command", **{"command-line": f"sendkey {name} 30"})
                time.sleep(.15)

        def screen():
            time.sleep(.25)
            path = folder / "screen.ppm"
            call("screendump", filename=str(path))
            if capture:
                capture.write_bytes(path.read_bytes())
            header, dims, depth, raw = path.read_bytes().split(b"\n", 3)
            assert (header, dims, depth) == (b"P6", b"1024 768", b"255")
            return raw

        def dialog_visible():
            # Restrict to the dialog area, excluding the map selection underline.
            return bytes.fromhex("74dfc5") * 440 in screen()[250*1024*3:500*1024*3]

        call("qmp_capabilities")
        guest.command("zparted", b"zparted")
        time.sleep(.8)
        name = [*"virtio", "minus", *"blk"]
        if case == "live":
            initial = screen()
            keys("g")
            assert not dialog_visible()
            assert bytes.fromhex("eac288") * 24 in initial
        elif case == "preview":
            original = screen()
            assert bytes.fromhex("edbf83") * 24 in original
            keys("right")
            assert bytes.fromhex("edbf83") * 24 not in screen()
            keys("left", "tab", "down", "down")
            keys("n")
            assert dialog_visible()
            keys("esc")
            keys("n", "3", "2", "ret")
            assert bytes.fromhex("c4adff") * 24 in screen()
            keys("u")
            assert bytes.fromhex("c4adff") * 24 not in screen()
            call("human-monitor-command", **{"command-line": "mouse_move 10 78"})
            time.sleep(.2)
            for state in (1, 0):
                call("human-monitor-command", **{"command-line": f"mouse_button {state}"})
                time.sleep(.2)
            assert dialog_visible()
            keys("6", "4", "ret")
            assert dialog_visible()
            keys("backspace", "backspace", "4", "8", "ret")
            assert bytes.fromhex("c4adff") * 24 in screen()
            keys("tab", "tab", "tab", "ret")
            keys(*"virtio", "minus", *"blkp3", "ret")
            assert bytes.fromhex("70d9b0") * 24 in screen()
            keys("l", *"data", "ret")
            assert bytes.fromhex("70d9b0") * 24 in screen()
            keys("a", "x", "ret")
            assert dialog_visible()
            keys("esc")
        else:
            if case == "fresh":
                keys("g", *name, "ret", "n", "1", "6", "ret")
                keys("tab", "tab", "ret", *name, "p", "1", "ret")
                keys("l", *"test", "ret")
            elif case == "delete":
                keys("tab", "down", "delete", *name, "p", "1", "ret")
            elif case == "recover":
                keys("tab", "tab", "tab", "ret", *name, "ret")
            else:
                if case == "many":
                    keys("tab", "up")
                else:
                    keys("tab", "down", "down")
                keys("n", "4", "8", "ret")
                if case == "many":
                    keys("tab", "tab", "tab", "ret", *name, "p", "1", "3", "ret")
                    keys("l", *"data", "ret")
            keys("a", *name, "ret")
            guest.read_until(b"[ZPARTED] ")
            result = guest.read_until(b"\n")
            if case in FAULTS:
                assert FAULTS[case][0].encode() in result and b"Partial" in result, result
            else:
                assert b"Applied and verified" in result, result
            assert bytes.fromhex("223438") * 100 in screen()
            if case == "fresh":
                # Edit a real volume, with a second device-name confirmation.
                keys("tab", "down", "l", *"renamed", "ret", *name, "p", "1", "ret")
                keys("a", *name, "ret")
                guest.read_until(b"[ZPARTED] ")
                assert b"Applied and verified" in guest.read_until(b"\n")
        keys("esc")
        guest.read_until(PROMPT)
        guest.poweroff()
    assert digest(other) == before[1]
    if case in ("live", "preview"):
        assert digest(target) == before[0]
    if case in FAULTS:
        assert valid_copy(target, 1) or valid_copy(target, 262143)
    elif case != "live":
        verify(target)
    if case == "delete":
        with target.open("rb") as disk:
            disk.seek(1024)
            assert disk.read(128) == bytes(128)
            assert disk.read(128) == entries[128:256]
    if case in ("many", "fresh"):
        with target.open("rb") as disk:
            disk.seek(1024)
            if case == "many":
                assert disk.read(len(entries)) == entries
            entry = disk.read(128)
            start, end = struct.unpack_from("<QQ", entry, 32)
            assert entry[:16].hex() == "a2a0d0ebe5b9334487c068b6b72699c7"
            assert end - start + 1 == (48 if case == "many" else 16) * 2048
            disk.seek(start * 512)
            volume = folder / "volume.img"
            volume.write_bytes(disk.read((end - start + 1) * 512))
        boot = volume.read_bytes()[:512]
        assert struct.unpack_from("<I", boot, 28)[0] == start
        assert (boot[71:82] == b"DATA       " if case == "many" else boot[43:54] == b"RENAMED    ")
        subprocess.run(["fsck.fat", "-n", volume], check=True)
    print(f"[OK] ZParted {case}", flush=True)


def valid_copy(path, lba):
    with path.open("rb") as disk:
        disk.seek(lba * 512)
        header = bytearray(disk.read(92))
        expected = struct.unpack_from("<I", header, 16)[0]
        header[16:20] = bytes(4)
        if header[:8] != b"EFI PART" or zlib.crc32(header) != expected:
            return False
        disk.seek(struct.unpack_from("<Q", header, 72)[0] * 512)
        return zlib.crc32(disk.read(16384)) == struct.unpack_from("<I", header, 88)[0]


FAULTS = {
    "backup-array": ("backup_array", 262111),
    "backup-header": ("backup_header", 262143),
    "backup-flush": ("flush_backup", None),
    "primary-array": ("primary_array", 2),
    "primary-header": ("primary_header", 1),
    "primary-flush": ("flush_primary", None),
}
CASES = ["live", "preview", "many", "fresh", "recover", "delete", *FAULTS]


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--iso", type=Path, default=Path("kernel.iso"))
    parser.add_argument("--capture", type=Path)
    parser.add_argument("--case", choices=CASES, action="append")
    args = parser.parse_args()
    for case in args.case or CASES:
        if case == "live" and not shutil.which("mcopy"):
            print("[SKIP] live USB fixture needs mcopy")
            continue
        with tempfile.TemporaryDirectory() as directory:
            test(Path(directory), args.iso, args.capture, case)
