"""Run Linux signal probes and interrupt real ring-3 tasks in a disposable VM."""
import os
import subprocess
import tempfile
import time
from pathlib import Path

from test_disk_safety import Guest, PROMPT, drive, transport

ROOT = Path(__file__).resolve().parents[1]

PROBE = r"""
asm(".global _start\n_start: mov 16(%rsp),%rdi; call entry; ud2\n"
    "restore: mov $15,%eax; syscall; ud2");
extern void restore(void);
static long call(long nr, long a, long b, long c, long d) {
    register long fourth asm("r10") = d;
    asm volatile("syscall" : "+a"(nr) : "D"(a),"S"(b),"d"(c),"r"(fourth)
                 : "rcx","r11","memory","cc");
    return nr;
}
#define check(x) do { if (!(x)) call(60, __LINE__,0,0,0); } while(0)
#define say(s) call(1,1,(long)s,sizeof(s)-1,0)
struct action { long handler, flags, restorer, mask; };
static volatile int seen, pid, status;
static void handle(int signum, int *info, void *context) {
    seen = signum;
    if (signum == 17) { pid = info[4]; status = info[6]; }
    asm volatile("pxor %%xmm12,%%xmm12" ::: "xmm12");
}
void entry(char *mode) {
    long delay[] = {60,0};
    if (*mode == 's') {
        say("SPINNING\n");
        for (;;) asm volatile("pause");
    }
    if (*mode == 'r') {
        say("READING\n");
        call(0,0,(long)delay,8,0);
        call(60,98,0,0,0);
    }
    if (*mode == 'w') {
        say("SLEEPING\n");
        call(35,(long)delay,0,0,0);
        call(60,97,0,0,0);
    }
    struct action act = {(long)handle,0x04000004,(long)restore,0};
    if (*mode == 'c') {
        act.flags = 0;
        act.restorer = 0;
        check(call(13,2,(long)&act,0,8) == 0);
        say("CATCHING\n");
        check(call(35,(long)delay,0,0,0) == -4 && seen == 2);
        say("CAUGHT SIGINT\n");
        call(60,0,0,0,0);
    }
    struct action old = {0};
    long me = call(39,0,0,0,0);
    check(call(13,9,(long)&act,0,8) == -22);
    check(call(13,15,1,0,8) == -14);
    check(call(13,15,(long)&act,0,8) == 0);
    check(call(13,15,0,(long)&old,8) == 0 && old.handler == act.handler);
    long mask = (1L<<14) | (1L<<8), prev = -1;
    check(call(14,0,(long)&mask,(long)&prev,8) == 0 && prev == 0);
    check(call(62,me,15,0,0) == 0 && seen == 0);
    asm volatile("movq %0,%%xmm12" :: "r"(12345L) : "xmm12");
    check(call(14,1,(long)&mask,(long)&prev,8) == 0 && prev == (1L<<14));
    long value;
    asm volatile("movq %%xmm12,%0" : "=r"(value));
    check(value == 12345 && seen == 15);
    check(call(13,17,(long)&act,0,8) == 0);
    struct action def = {0};
    check(call(13,15,(long)&def,0,8) == 0);
    for (int sig = 9; sig <= 15; sig += 6) {
        seen = 0;
        long child = call(57,0,0,0,0);
        if (!child) {
            call(35,(long)delay,0,0,0);
            call(60,96,0,0,0);
        }
        check(child > 0 && call(62,child,sig,0,0) == 0);
        int result = 0;
        check(call(61,child,(long)&result,0,0) == child);
        check(result == sig && seen == 17 && pid == child && status == sig);
    }
    say("SIGNAL PROBE OK\n");
    call(60,0,0,0,0);
}
"""


def main():
    with tempfile.TemporaryDirectory() as tmp:
        folder = Path(tmp)
        src = folder / "signals.c"
        src.write_text(PROBE)
        binary = folder / "signals"
        subprocess.run(["zig", "cc", "-O2", "-mcpu=baseline", "-nostdlib", "-ffreestanding", "-static",
                        "-fno-stack-protector", "-no-pie", "-Wl,--image-base=0x400000",
                        src, "-o", binary], check=True)
        disk = folder / "signals.img"
        with disk.open("wb") as image:
            image.truncate(64 << 20)
        subprocess.run(["mformat", "-i", disk, "::"], check=True)
        subprocess.run(["mcopy", "-i", disk, binary, "::signals"], check=True)
        monitor = folder / "monitor"
        os.mkfifo(str(monitor) + ".in")
        os.mkfifo(str(monitor) + ".out")
        devices = transport("virtio")[1] + ["-monitor", f"pipe:{monitor}"]
        with Guest(ROOT / "kernel.iso", drive(disk, "target"), devices, timeout=15) as guest:
            guest.read_until(PROMPT)
            prefix = "exec /mnt/disk/signals "
            out = guest.command(prefix + "probe")
            assert b"SIGNAL PROBE OK" in out and b"exited with code 0" in out, out
            print("[PASS] masks, rt_sigreturn, XMM, SIGKILL, SIGTERM, SIGCHLD and wait4")
            with open(str(monitor) + ".in", "wb", buffering=0) as hmp:
                for mode, marker, via in (
                    ("spin", b"SPINNING", "PS/2"),
                    ("read", b"READING", "COM1"),
                    ("catch", b"CATCHING", "COM1"),
                    ("wait", b"SLEEPING", "COM1"),
                    ("spin", b"SPINNING", "COM1"),
                ):
                    guest.command(prefix + mode, marker)
                    time.sleep(0.15)
                    if via == "PS/2":
                        hmp.write(b"sendkey ctrl-c\n")
                    else:
                        guest.process.stdin.write(b"\x03")
                        guest.process.stdin.flush()
                    out = guest.read_until(PROMPT)
                    assert b"EXCEPTION" not in out, out
                    if mode == "catch":
                        assert b"CAUGHT SIGINT" in out and b"exited with code 0" in out, out
                    else:
                        assert b"exited with code 130" in out, out
                    print(f"[PASS] {via} Ctrl+C during {mode}")
            guest.command("console serial on")
            out = guest.command("echo alive")
            assert b"alive" in out.splitlines(), out
            print("[PASS] shell resumed after Ctrl+C")
            guest.poweroff()


if __name__ == "__main__":
    main()
