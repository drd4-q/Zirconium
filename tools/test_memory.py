"""Exercise user memory and waits on a temporary FAT16 disk with a production ISO."""
import subprocess
import tempfile
from pathlib import Path

from test_fork import free_pages
from test_disk_safety import Guest, drive, transport

ROOT = Path(__file__).resolve().parents[1]
PROBE = r"""
asm(".global _start\n_start: mov 16(%rsp),%rdi; call entry; ud2");
static long call(long nr, long a, long b, long c, long d) {
    register long fourth asm("r10") = d;
    asm volatile("syscall" : "+a"(nr) : "D"(a),"S"(b),"d"(c),"r"(fourth)
                 : "rcx","r11","memory","cc");
    return nr;
}
#define check(x) do { if (!(x)) call(60, __LINE__,0,0,0); } while(0)
#define say(s) call(1,1,(long)s,sizeof(s)-1,0)
static volatile unsigned char data[] = {0xc3};
void entry(char *mode) {
    long a = call(9,0,8192,3,0x22);
    check(a > 0);
    volatile int *p = (void*)a;
    *p = 123;
    if (*mode == 'b') *(volatile int*)0x50003000 = 4;
    if (*mode == 'x') ((void(*)(void))data)();
    if (*mode == 't') *(volatile char*)entry = 0;
    check(call(10,a,4096,1,0)==0);
    if (*mode == 'r') *p = 1;
    check(call(0,0,a,1,0)==-14);
    check(call(10,a,4096,0,0)==0);
    check(call(1,1,a,1,0)==-14);
    check(call(10,a,4096,3,0)==0 && *p==123);
    check(call(10,a,4096,7,0)==-13);
    check(call(11,a+4096,1,0,0)==0);
    if (*mode == 'u') p[1024] = 2;
    check(call(1,1,a+4095,2,0)==-14);
    check(call(10,a,8192,1,0)==-12);
    *p = 1;
    long b = call(9,0,4096,3,0x21);
    check(b==a+4096);
    volatile int *shared = (void*)b;
    check(*shared==0 && call(202,b,0,1,0)==-11);
    long ts[] = {0,20000000};
    check(call(202,b,128,0,(long)ts)==-110);
    long pid = call(57,0,0,0,0);
    if (!pid) {
        *p = 2;
        *shared = 7;
        check(call(202,b,0,7,0)==0 && *shared==8);
        *shared = 9;
        call(60,0,0,0,0);
    }
    check(pid>0 && *p==1 && *shared==7);
    check(call(202,b,129,1,0)==0);
    *shared = 8;
    check(call(202,b,1,1,0)==1);
    int status = -1;
    check(call(61,pid,(long)&status,0,0)==pid && !status && *shared==9);
    say("MEMORY OK\n");
    int fds[2];
    check(call(22,(long)fds,0,0,0)==0);
    struct { int fd; short events, revents; } f = {fds[0],1,-1};
    check(call(7,(long)&f,1,20,0)==0 && !f.revents);
    long set = 1L<<fds[0], zero[2]={0};
    register long timeout asm("r8")=(long)zero;
    register long except asm("r10")=0;
    long rc=23;
    asm volatile("syscall":"+a"(rc):"D"(fds[0]+1),"S"(&set),"d"(0),"r"(except),"r"(timeout):"rcx","r11","memory","cc");
    check(rc==0 && !set);
    check(call(1,fds[1],a,1,0)==1);
    check(call(7,(long)&f,1,0,0)==1 && f.revents==1);
    set=1L<<fds[0];
    rc=23;
    asm volatile("syscall":"+a"(rc):"D"(fds[0]+1),"S"(&set),"d"(0),"r"(except),"r"(timeout):"rcx","r11","memory","cc");
    check(rc==1 && set==(1L<<fds[0]));
    say("READY OK\n");
    call(60,0,0,0,0);
}
"""


def main():
    with tempfile.TemporaryDirectory() as tmp:
        folder = Path(tmp)
        src = folder / "memory.c"
        src.write_text(PROBE)
        binary = folder / "memory"
        subprocess.run(["zig", "cc", "-O2", "-mcpu=baseline", "-nostdlib", "-ffreestanding",
                        "-static", "-fno-stack-protector", "-no-pie", "-Wl,--image-base=0x400000",
                        src, "-o", binary], check=True)
        disk = folder / "memory.img"
        with disk.open("wb") as image:
            image.truncate(64 << 20)
        subprocess.run(["mformat", "-i", disk, "::"], check=True)
        subprocess.run(["mcopy", "-i", disk, binary, ROOT / "samples/hello.exe", "::"], check=True)
        with Guest(ROOT / "kernel.iso", drive(disk, "target"), transport("virtio")[1], timeout=15) as guest:
            guest.ready()
            out = guest.command("exec /mnt/disk/hello.exe")
            assert b"exited with code 0" in out and b"EXCEPTION" not in out, out
            print("[PASS] PE as first user program")
            before = free_pages(guest)
            prefix = "exec /mnt/disk/memory "
            out = guest.command(prefix + "probe")
            assert b"MEMORY OK" in out and b"READY OK" in out and b"EXCEPTION" not in out, out
            print("[PASS] mmap, mprotect, munmap, EFAULT, shared fork, futex, poll and select")
            for mode in ("bad", "readonly", "unmapped", "text", "xdata"):
                out = guest.command(prefix + mode)
                assert b"Ring 3 fault (exception 14)" in out, out
                print(f"[PASS] isolated page fault ({mode})")
            out = guest.command("exec /mnt/disk/hello.exe")
            assert b"exited with code 0" in out and b"EXCEPTION" not in out, out
            print("[PASS] PE execution after faults")
            after = free_pages(guest)
            assert before == after, (before, after)
            print(f"[PASS] free pages {before} -> {after}")
            guest.poweroff()


if __name__ == "__main__":
    main()
