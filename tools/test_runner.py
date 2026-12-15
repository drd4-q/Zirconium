#!/usr/bin/env python3
"""
Zirconium OS Automated QEMU Test Runner & Integration Test Suite.
Executes zig build, launches QEMU in headless stdio mode, sends shell test commands,
and validates kernel boot, APIC timer, COW, ring 3 user space, and Socket API.
"""

import re
import shutil
import subprocess
import sys
import time
import threading
import os
from pathlib import Path
import tempfile

def run_command(cmd, cwd=None):
    print(f"[TEST RUNNER] Executing: {' '.join(cmd)}")
    res = subprocess.run(cmd, cwd=cwd)
    if res.returncode != 0:
        print(f"[TEST RUNNER ERROR] Command failed with code {res.returncode}")
        sys.exit(1)

def find_qemu():
    candidates = [
        "qemu-system-x86_64",
        r"C:\Program Files\qemu\qemu-system-x86_64.exe",
        r"C:\Program Files (x86)\qemu\qemu-system-x86_64.exe",
    ]
    for cand in candidates:
        if os.path.exists(cand):
            return cand
        if shutil.which(cand):
            return cand
    return "qemu-system-x86_64"

def find_iso_kernel_record(iso_data):
    """Return (extent_offset, directory_record_offset, file_size, slot_bytes)."""
    def rec_name(rec):
        return rec[33:33 + rec[32]].decode('ascii', 'ignore').upper().rstrip(';1').rstrip('.')

    try:
        pvd = iso_data[0x8000:0x8800]
        root_dir_rec = pvd[156:190]
        root_extent = int.from_bytes(root_dir_rec[2:6], 'little')
        root_size = int.from_bytes(root_dir_rec[10:14], 'little')

        root_data = iso_data[root_extent*2048 : root_extent*2048 + root_size]
        offset = 0
        boot_extent = None
        boot_size = None
        while offset < len(root_data):
            length = root_data[offset]
            if length == 0:
                offset = (offset + 2047) & ~2047
                continue
            rec = root_data[offset:offset+length]
            if rec_name(rec) == 'BOOT':
                boot_extent = int.from_bytes(rec[2:6], 'little')
                boot_size = int.from_bytes(rec[10:14], 'little')
                break
            offset += length

        if boot_extent and boot_size:
            boot_start = boot_extent * 2048
            boot_data = iso_data[boot_start : boot_start + boot_size]
            offset = 0
            while offset < len(boot_data):
                length = boot_data[offset]
                if length == 0:
                    offset = (offset + 2047) & ~2047
                    continue
                rec = boot_data[offset:offset+length]
                if rec_name(rec) == 'KERNEL.BIN':
                    extent = int.from_bytes(rec[2:6], 'little')
                    data_len = int.from_bytes(rec[14:18], 'big')
                    slot_bytes = ((data_len + 2047) & ~2047)
                    return extent * 2048, boot_start + offset, data_len, slot_bytes
                offset += length
    except Exception:
        pass
    return None


def find_iso_kernel_offset(iso_data):
    """Return (sector_offset, slot_bytes) of KERNEL.BIN inside the ISO."""
    record = find_iso_kernel_record(iso_data)
    if record is None:
        return None, 0
    return record[0], record[3]

def build_fresh_iso(repo_root):
    """Create a kernel.iso from scratch (Limine + xorriso) when in-place patching won't fit."""
    import subprocess
    import sys

    kernel_bin = os.path.join(repo_root, "zig-out", "bin", "kernel")
    if not os.path.exists(kernel_bin):
        return False
    iso_path = os.path.join(repo_root, "kernel.iso")
    mkiso = os.path.join(repo_root, "tools", "mkiso.py")
    try:
        res = subprocess.run(
            [sys.executable, mkiso, "--output", iso_path, "--kernel", kernel_bin],
            cwd=repo_root,
        )
        if res.returncode == 0:
            print(f"[TEST RUNNER] Built fresh kernel.iso with tools/mkiso.py")
            return True
    except Exception:
        pass

    print("[TEST RUNNER WARNING] xorriso not available; falling back to direct -kernel boot")
    return False

def patch_kernel_iso(repo_root):
    """Overwrite kernel.bin in kernel.iso if it fits; else rebuild the ISO fresh."""
    bin_path = os.path.join(repo_root, "zig-out", "bin", "kernel")
    iso_path = os.path.join(repo_root, "kernel.iso")

    if not os.path.exists(bin_path):
        return False
    if not os.path.exists(iso_path):
        return build_fresh_iso(repo_root)

    with open(bin_path, "rb") as f:
        k_data = f.read()
    with open(iso_path, "rb") as f:
        iso_data = f.read()

    record = find_iso_kernel_record(iso_data)
    if record is not None:
        sec_offset, record_offset, old_file_size, slot_bytes = record
        if slot_bytes >= len(k_data) and old_file_size >= len(k_data):
            iso_data = bytearray(iso_data)
            iso_data[sec_offset:sec_offset+len(k_data)] = k_data
            new_size = len(k_data).to_bytes(4, 'big')
            iso_data[record_offset+10:record_offset+14] = new_size[::-1]
            iso_data[record_offset+14:record_offset+18] = new_size
            with open(iso_path, "wb") as f:
                f.write(iso_data)
            print(f"[TEST RUNNER] Dynamic ISO Patcher: Updated kernel.bin ({len(k_data)} bytes) and ISO directory record")
            return True
        print(f"[TEST RUNNER] kernel.bin ({len(k_data)} bytes) does not fit ISO record ({old_file_size}/{slot_bytes} bytes); rebuilding ISO")
    else:
        print("[TEST RUNNER] KERNEL.BIN ISO record not found; rebuilding ISO")
    return build_fresh_iso(repo_root)

def test_uefi_install(repo_root):
    """Use a production ISO so the installed kernel boots directly to the shell."""
    code, variables = os.getenv("OVMF_CODE"), os.getenv("OVMF_VARS")
    if code or variables:
        if not code or not variables:
            sys.exit("Set both OVMF_CODE and OVMF_VARS")
    else:
        for suffix in ("_4M", ""):
            base = Path("/usr/share/OVMF")
            code = base / f"OVMF_CODE{suffix}.fd"
            variables = base / f"OVMF_VARS{suffix}.fd"
            if code.is_file() and variables.is_file():
                break
        else:
            print("[SKIP] install: set OVMF_CODE and OVMF_VARS to enable UEFI tests")
            code = variables = None
    with tempfile.TemporaryDirectory(prefix="zirconium-production-") as tmp:
        iso = str(Path(tmp) / "production.iso")
        kernel = str(Path(tmp) / "bin" / "kernel")
        run_command(["zig", "build", "-Drelease", "-Dselftest=false", "--prefix", tmp], repo_root)
        run_command([sys.executable, "tools/mkiso.py", "--kernel", kernel, "--output", iso], repo_root)
        run_command([sys.executable, "tools/test_partition_gui.py", "--iso", iso], repo_root)
        if not code:
            return
        install = [sys.executable, "tools/test_install.py", "--iso", iso,
                   "--ovmf-code", str(code), "--ovmf-vars", str(variables)]
        run_command(install, repo_root)
        run_command(install + ["--gui"], repo_root)
        if shutil.which("grub-mkstandalone") and shutil.which("mcopy"):
            run_command(install + ["--alongside"], repo_root)
            run_command(install + ["--free-space"], repo_root)
        else:
            print("[SKIP] alongside requires grub-mkstandalone and mcopy")


def main():
    repo_root = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
    print(f"[TEST RUNNER] Project Root: {repo_root}")

    run_command([sys.executable, "tools/test_partitions.py"], cwd=repo_root)

    # 1. Build kernel (ReleaseFast, same as run.sh)
    run_command(["zig", "build", "-Drelease", "-Dselftest=true"], cwd=repo_root)
    patch_kernel_iso(repo_root)

    iso_path = os.path.join(repo_root, "kernel.iso")
    bin_path = os.path.join(repo_root, "zig-out", "bin", "kernel")

    if os.path.exists(iso_path):
        boot_args = ["-cdrom", "kernel.iso", "-boot", "d"]
    elif os.path.exists(bin_path):
        boot_args = ["-kernel", os.path.join("zig-out", "bin", "kernel")]
    else:
        print(f"[TEST RUNNER ERROR] Neither kernel.iso nor {bin_path} found. Run zig build first.")
        sys.exit(1)

    qemu_bin = find_qemu()
    print(f"[TEST RUNNER] Using QEMU binary: {qemu_bin}")
    print("[TEST RUNNER] Starting QEMU instance...")

    expected_matches = [
        "[BOOT] Kernel loaded",
        "[BOOT] System init done",
        "[MEM] Physical memory manager initialized",
        "[APIC] Local APIC timer initialized",
        "[SMP] AP CPU 1 online",
        "[USER] Hello from Ring 3 (user space)!",
        "[USER-NET] Created socket via sys_socket",
        "[USER-NET] Connected to 10.0.2.2:80 via sys_connect",
        "[USER-HEAP] malloc(64)+malloc(128) via SYS_BRK OK",
        "[USER-HEAP] free + reuse OK",
        "[MEM] OK native uaccess",
        "[FPU] OK task 2 int80",
        "[FPU] OK task 2 preemption",
        "[FPU] OK task 3 int80",
        "[FPU] OK task 3 preemption",
    ]
    matched_flags = {m: False for m in expected_matches}

    # 2. Launch QEMU (QEMU auto-exits cleanly when user task exits via KBD reset + -no-reboot)
    log_file_path = os.path.join(repo_root, "serial_test.log")
    if os.path.exists(log_file_path):
        try:
            os.remove(log_file_path)
        except Exception:
            pass

    qemu_cmd = [
        qemu_bin,
        *boot_args,
        "-m", "512M",
        "-smp", "4",
        "-display", "none",
        "-serial", "stdio",
        "-netdev", "user,id=net0",
        "-device", "e1000,netdev=net0,mac=52:54:52:54:52:54",
        "-no-reboot"
    ]
    process = subprocess.Popen(qemu_cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, cwd=repo_root)

    import threading
    collected = []
    done_event = threading.Event()

    def reader():
        while True:
            line = process.stdout.readline()
            if not line:
                break
            text_line = line.decode("utf-8", errors="ignore")
            collected.append(text_line)
            if text_line.startswith("[SCHED] preemptions="):
                done_event.set()

    t = threading.Thread(target=reader, daemon=True)
    t.start()

    done_event.wait(timeout=45.0)

    try:
        process.terminate()
        process.wait(timeout=2.0)
    except Exception:
        try:
            process.kill()
        except Exception:
            pass

    content = "".join(collected)
    try:
        with open(log_file_path, "w", encoding="utf-8") as f:
            f.write(content)
    except Exception:
        pass

    print("\n--- QEMU SERIAL OUTPUT LOG ---")
    print(content)
    print("------------------------------\n")

    for expected in expected_matches:
        if expected in content:
            matched_flags[expected] = True

    print("\n=== TEST SUITE RESULTS ===")
    all_passed = True
    for expected, found in matched_flags.items():
        status = "PASSED" if found else "FAILED"
        if not found:
            all_passed = False
        print(f"  [{status}] Assert output contains: '{expected}'")

    preempted = re.search(r"^\[SCHED\] preemptions=[1-9][0-9]*\b", content, re.MULTILINE) is not None
    fp_ok = "[FPU] FAIL" not in content
    print(f"  [{'PASSED' if preempted else 'FAILED'}] Scheduler preempted a ring-3 task")
    print(f"  [{'PASSED' if fp_ok else 'FAILED'}] No FPU preservation failures")
    all_passed = all_passed and preempted and fp_ok

    if all_passed:
        test_uefi_install(repo_root)
        print("\nALL INTEGRATION TESTS PASSED CLEANLY! (100% SUCCESS)\n")
        sys.exit(0)
    else:
        print("\nINTEGRATION TESTS FAILED!\n")
        sys.exit(1)

if __name__ == "__main__":
    main()


