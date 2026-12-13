"""Exercise a real external BusyBox applet on a temporary FAT16 image."""
import re
import subprocess
import tempfile
from pathlib import Path

from test_disk_safety import Guest, PROMPT, drive, transport

ROOT = Path(__file__).resolve().parents[1]


# No libc wrappers. Exercise each process syscall, failed exec and wait status.
PROBE = r"""
.global _start
_start:
    sub $16,%rsp
    mov $57,%r12d
again:
    movq $0,(%rsp)
    mov %r12d,%eax
    mov $17,%edi
    xor %esi,%esi
    syscall
    test %eax,%eax
    js fail
    jz child
    mov %eax,%edi
    lea 8(%rsp),%rsi
    xor %edx,%edx
    xor %r10d,%r10d
    mov $61,%eax
    syscall
    cmp %edi,%eax
    jne fail
    cmpl $0x0700,8(%rsp)
    jne fail
    cmp $58,%r12d
    sete %al
    cmp %al,(%rsp)
    jne fail
    dec %r12d
    cmp $56,%r12d
    je again
    cmp $55,%r12d
    jne success
    mov $58,%r12d
    jmp again
child:
    movb $1,(%rsp)
    lea bad(%rip),%rdi
    xor %esi,%esi
    xor %edx,%edx
    mov $59,%eax
    syscall
    cmp $-8,%rax
    jne fail
    mov $7,%edi
    jmp exit
success:
    xor %edi,%edi
    jmp exit
fail:
    mov $99,%edi
exit:
    mov $60,%eax
    syscall
bad:
    .asciz "/mnt/disk/bad"
"""


def add_probe(directory, image):
    source = directory / "probe.S"
    source.write_text(PROBE)
    program = directory / "probe"
    subprocess.run(
        ["zig", "cc", "-nostdlib", "-static", "-no-pie",
         "-Wl,--image-base=0x400000", source, "-o", program],
        check=True,
    )
    subprocess.run(["mcopy", "-i", image, program, "::probe"], check=True)
    subprocess.run(["mcopy", "-i", image, source, "::bad"], check=True)


def free_pages(guest):
    output = guest.command("mem")
    match = re.search(rb"Free pages:\s+(\d+)", output)
    assert match, output
    return int(match[1])


def main():
    with tempfile.TemporaryDirectory() as tmp:
        image = Path(tmp) / "fork.img"
        with image.open("wb") as disk:
            disk.truncate(64 << 20)
        subprocess.run(["mformat", "-i", image, "::"], check=True)
        for name in ("busybox", "ls"):
            subprocess.run(["mcopy", "-i", image, ROOT / "samples/busybox", "::" + name], check=True)
        add_probe(Path(tmp), image)
        with Guest(ROOT / "kernel.iso", drive(image, "target"), transport("virtio")[1], timeout=60) as guest:
            guest.read_until(PROMPT)
            out = guest.command('exec /mnt/disk/busybox sh -c "ls; echo ok"').replace(b"\r", b"")
            print(out.decode(errors="replace"))
            assert b"[SCHED] fork child=" in out
            assert out.count(b"[PROC] Process exited with code 0") == 2
            assert b"\nok\n" in out
            assert b"dev" in out and b"proc" in out and b"tmp" in out
            probe = guest.command("exec /mnt/disk/probe")
            print(probe.decode(errors="replace"))
            assert probe.count(b"[PROC] Process exited with code 7") == 3
            assert b"[PROC] Process exited with code 0" in probe
            guest.command("console serial on")
            before = free_pages(guest)
            for _ in range(3):
                repeat = guest.command("exec /mnt/disk/probe")
                assert b"[PROC] Process exited with code 0" in repeat, repeat
            after = free_pages(guest)
            assert before == after, (before, after)
            print(f"[PASS] fork/clone/vfork, failed execve, wait4, free pages {before} -> {after}")
            guest.poweroff()
    print("[PASS] BusyBox sh ran external ls and resumed the parent")


if __name__ == "__main__":
    main()
