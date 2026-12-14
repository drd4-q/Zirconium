"""Exercise the preview with real PS/2 events and inspect QEMU's framebuffer."""
import argparse
import json
from pathlib import Path
import socket
import tempfile
import time

from test_disk_safety import Guest, PROMPT, drive
from test_partitions import digest, image, verify


def test(folder, iso, capture):
    target = image(folder, "preview", [(2048, 67583), (196608, 245759)])
    other = image(folder, "4k")
    before = [digest(target), digest(other)]
    monitor = folder / "monitor"
    devices = ["-device", "virtio-blk-pci,drive=target",
               "-device", "nvme,id=ctrl,serial=ZPARTED",
               "-device", "nvme-ns,bus=ctrl,nsid=2,drive=large,logical_block_size=4096,physical_block_size=4096",
               "-qmp", f"unix:{monitor},server=on,wait=off"]
    with Guest(iso, drive(target, "target") + drive(other, "large"), devices) as guest, \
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

        call("qmp_capabilities")
        guest.command("zparted", b"zparted")
        time.sleep(.8)
        original = screen()
        assert bytes.fromhex("edbf83") * 24 in original
        keys("right")
        assert bytes.fromhex("edbf83") * 24 not in screen()
        keys("left", "tab", "down", "down")
        keys("n")
        assert bytes.fromhex("74dfc5") * 440 in screen()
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
        assert bytes.fromhex("74dfc5") * 440 in screen()
        keys("6", "4", "ret")
        assert bytes.fromhex("74dfc5") * 440 in screen()
        keys("backspace", "backspace", "4", "8", "ret")
        assert bytes.fromhex("c4adff") * 24 in screen()
        keys("tab", "tab", "tab", "ret")
        keys(*"virtio", "minus", *"blkp3", "ret")
        assert bytes.fromhex("70d9b0") * 24 in screen()
        keys("l", *"data", "ret")
        assert bytes.fromhex("70d9b0") * 24 in screen()
        keys("esc")
        guest.read_until(PROMPT)
        guest.poweroff()
    assert before == [digest(target), digest(other)]
    verify(target)
    print("[OK] ZParted keyboard, mouse, unsupported namespace, undo and unchanged images")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--iso", type=Path, default=Path("kernel.iso"))
    parser.add_argument("--capture", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as directory:
        test(Path(directory), args.iso, args.capture)
