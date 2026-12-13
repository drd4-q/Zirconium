"""Pipe and redirection checks on a disposable QEMU FAT16 disk."""
import subprocess
import tempfile
from pathlib import Path

from test_disk_safety import Guest, PROMPT, drive, transport

ROOT = Path(__file__).resolve().parents[1]


# Check independent pipe2 flags, duplicated ends, EOF, EPIPE and append after
# a seek. The image content is verified on the host after QEMU powers down.
PROBE = r"""
.global _start
_start:
    sub $32,%rsp
    mov $293,%eax
    mov %rsp,%rdi
    mov $0x80800,%esi
    syscall
    test %rax,%rax
    jne fail
    mov (%rsp),%r12d
    mov 4(%rsp),%r13d
    mov $72,%eax
    mov %r12d,%edi
    mov $1,%esi
    syscall
    cmp $1,%eax
    jne fail
    xor %eax,%eax
    lea 8(%rsp),%rsi
    mov $1,%edx
    syscall
    cmp $-11,%rax
    jne fail
    mov $32,%eax
    mov %r13d,%edi
    syscall
    test %eax,%eax
    js fail
    mov %eax,%r14d
    mov $3,%eax
    syscall
    mov %r14d,%edi
    mov $1,%eax
    lea byte(%rip),%rsi
    syscall
    cmp $1,%rax
    jne fail
    mov $3,%eax
    syscall
    mov %r12d,%edi
    lea 8(%rsp),%rsi
    xor %eax,%eax
    syscall
    cmp $1,%rax
    jne fail
    cmpb $65,8(%rsp)
    jne fail
    xor %eax,%eax
    syscall
    test %rax,%rax
    jne fail
    mov $3,%eax
    syscall
    mov $22,%eax
    mov %rsp,%rdi
    syscall
    test %rax,%rax
    jne fail
    mov $3,%eax
    mov (%rsp),%edi
    syscall
    mov 4(%rsp),%edi
    mov $1,%eax
    lea byte(%rip),%rsi
    syscall
    cmp $-32,%rax
    jne fail
    mov $2,%eax
    lea path(%rip),%rdi
    mov $0x401,%esi
    syscall
    test %eax,%eax
    js fail
    mov %eax,%edi
    mov $8,%eax
    xor %esi,%esi
    xor %edx,%edx
    syscall
    test %rax,%rax
    jne fail
    mov $1,%eax
    lea byte(%rip),%rsi
    mov $1,%edx
    syscall
    cmp $1,%rax
    jne fail
    xor %edi,%edi
    jmp exit
fail:
    mov $99,%edi
exit:
    mov $60,%eax
    syscall
path: .asciz "log"
byte: .ascii "A"
"""


def main():
    with tempfile.TemporaryDirectory() as tmp:
        folder = Path(tmp)
        image = folder / "pipes.img"
        with image.open("wb") as disk:
            disk.truncate(64 << 20)

        def put(source, name):
            subprocess.run(["mcopy", "-i", image, source, "::" + name], check=True)

        subprocess.run(["mformat", "-i", image, "::"], check=True)
        for name in ("busybox", "cat", "grep"):
            put(ROOT / "samples/busybox", name)
        source = folder / "probe.S"
        source.write_text(PROBE)
        probe = folder / "probe"
        subprocess.run(["zig", "cc", "-nostdlib", "-static", "-no-pie",
                        "-Wl,--image-base=0x400000", source, "-o", probe], check=True)
        put(probe, "probe")
        data = b"alpha\nx-ray\nno\nfox\n" * 600
        (folder / "file").write_bytes(data)
        put(folder / "file", "file")
        with Guest(ROOT / "kernel.iso", drive(image, "target"), transport("virtio")[1], timeout=40) as guest:
            guest.read_until(PROMPT)
            guest.command("cd /mnt/disk")

            def run(cmd):
                out = guest.command(cmd)
                assert b"EXCEPTION" not in out and b"exited with code 0" in out, (cmd, out)
                return out

            run('exec /mnt/disk/busybox sh -c "cat file | grep x > out"')
            run("cat < file | grep x | cat > native")
            run("echo overwrite-me > log")
            run("echo first > log")
            run("echo second | cat >> log")
            run('exec /mnt/disk/busybox sh -c "echo third >> log"')
            run("exec /mnt/disk/probe")
            run("cat < log > copy")
            run("echo in-ram > /tmp/ram")
            run("echo appended >> /tmp/ram")
            run("cat /tmp/ram > ramcopy")
            guest.command("console serial on")
            guest.poweroff()

        def check(name, expected):
            subprocess.run(["mcopy", "-i", image, "::" + name, folder / name], check=True)
            actual = (folder / name).read_bytes()
            assert actual == expected, (name, len(actual), actual[:80])

        check("out", b"x-ray\nfox\n" * 600)
        print("[PASS] BusyBox sh: cat file | grep x > out")
        check("native", b"x-ray\nfox\n" * 600)
        check("copy", b"first\nsecond\nthird\nA")
        check("ramcopy", b"in-ram\nappended\n")
        print("[PASS] pipe2 flags, dup, EOF, EPIPE and append after lseek")
        print("[PASS] Zirconium: three stages, <, >, >> and Linux append")


if __name__ == "__main__":
    main()
