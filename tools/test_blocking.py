"""QEMU regression for a sleeping child, blocking wait4 and delayed console input."""
import re
import subprocess
import tempfile
import time
from pathlib import Path

from test_disk_safety import Guest, PROMPT, drive, transport

ROOT = Path(__file__).resolve().parents[1]

PROBE = r"""
.global _start
.macro message label
    mov $1,%eax
    mov $1,%edi
    lea \label(%rip),%rsi
    mov $\label\()_len,%edx
    syscall
.endm
_start:
    sub $32,%rsp
    # Read through the descriptor path, independently of the ELF loader.
    mov $2,%eax
    lea path(%rip),%rdi
    xor %esi,%esi
    syscall
    test %eax,%eax
    js fail
    mov %eax,%edi
    xor %eax,%eax
    mov %rsp,%rsi
    mov $4,%edx
    syscall
    cmp $4,%rax
    jne fail
    cmpl $0x464c457f,(%rsp)
    jne fail
    mov $3,%eax
    syscall
    mov $57,%eax
    syscall
    test %eax,%eax
    js fail
    jz child
    mov %eax,%r12d
    message parent
    # WNOHANG sees a live, sleeping child.
    mov $61,%eax
    mov %r12d,%edi
    xor %esi,%esi
    mov $1,%edx
    xor %r10d,%r10d
    syscall
    test %rax,%rax
    jne fail
    # Both tasks now sleep. The timer must switch from the parent's
    # kernel continuation back to the child when its deadline arrives.
    movq $0,(%rsp)
    # Budget 65 guest ticks for the 55-idle-tick assertion. Host-side
    # input delay does not guarantee any particular number of guest ticks.
    movq $650000000,8(%rsp)
    mov $35,%eax
    mov %rsp,%rdi
    xor %esi,%esi
    syscall
    message waiting
    mov $61,%eax
    mov %r12d,%edi
    mov %rsp,%rsi
    xor %edx,%edx
    xor %r10d,%r10d
    syscall
    cmp %r12d,%eax
    jne fail
    cmpl $0x0700,(%rsp)
    jne fail
    message reaped
    xor %edi,%edi
    jmp exit
child:
    mov $12345,%eax
    movd %eax,%xmm8
    message sleeping
    movq $0,(%rsp)
    movq $300000000,8(%rsp)
    mov $35,%eax
    mov %rsp,%rdi
    xor %esi,%esi
    syscall
    test %rax,%rax
    jne fail
    message reading
    xor %eax,%eax
    xor %edi,%edi
    mov %rsp,%rsi
    mov $8,%edx
    syscall
    cmp $2,%rax
    jne fail
    cmpw $0x0a78,(%rsp)
    jne fail
    movd %xmm8,%eax
    cmp $12345,%eax
    jne fail
    mov $7,%edi
    jmp exit
fail:
    mov $99,%edi
exit:
    mov $60,%eax
    syscall
path: .asciz "/mnt/disk/block"
sleeping: .ascii "child sleeping\n"
.set sleeping_len, .-sleeping
parent: .ascii "parent running\n"
.set parent_len, .-parent
waiting: .ascii "parent waiting\n"
.set waiting_len, .-waiting
reading: .ascii "child reading\n"
.set reading_len, .-reading
reaped: .ascii "parent reaped\n"
.set reaped_len, .-reaped
"""


def main():
    with tempfile.TemporaryDirectory() as tmp:
        folder = Path(tmp)
        source = folder / "block.S"
        source.write_text(PROBE)
        binary = folder / "block"
        subprocess.run(["zig", "cc", "-nostdlib", "-static", "-no-pie",
                        "-Wl,--image-base=0x400000", source, "-o", binary], check=True)
        disk = folder / "test.img"
        with disk.open("wb") as image:
            image.truncate(64 << 20)
        subprocess.run(["mformat", "-i", disk, "::"], check=True)
        subprocess.run(["mcopy", "-i", disk, binary, "::block"], check=True)
        with Guest(ROOT / "kernel.iso", drive(disk, "target"), transport("virtio")[1]) as guest:
            guest.read_until(PROMPT)
            first = guest.command("exec /mnt/disk/block", b"parent waiting")
            assert first.index(b"child sleeping") < first.index(b"parent running"), first
            assert first.index(b"parent running") < first.index(b"child reading"), first
            time.sleep(0.2)
            last = guest.command("x")
            assert b"parent reaped" in last and b"exited with code 0" in last, last
            counters = re.search(rb"idle_ticks=(\d+) wait_switches=(\d+)", last)
            assert counters, last
            idle, switches = map(int, counters.groups())
            assert idle >= 55 and switches >= 3, (idle, switches)
            guest.command("console serial on")
            guest.poweroff()
            print(f"[PASS] child sleep/read, parent run/wait4, idle_ticks={idle} wait_switches={switches}")


if __name__ == "__main__":
    main()
