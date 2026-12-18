#!/usr/bin/env python3
"""Conservative, dependency-free memory preflight for the local llama.cpp launcher."""
from __future__ import annotations

import argparse
import ctypes
import json
import os
import platform
import re
import subprocess
import sys
from pathlib import Path

GIB = 1024 ** 3


def available_memory() -> tuple[int, int]:
    """Return (available bytes, total bytes) using native OS information."""
    system = platform.system()
    if system == "Windows":
        class MEMORYSTATUSEX(ctypes.Structure):
            _fields_ = [
                ("dwLength", ctypes.c_ulong), ("dwMemoryLoad", ctypes.c_ulong),
                ("ullTotalPhys", ctypes.c_ulonglong), ("ullAvailPhys", ctypes.c_ulonglong),
                ("ullTotalPageFile", ctypes.c_ulonglong), ("ullAvailPageFile", ctypes.c_ulonglong),
                ("ullTotalVirtual", ctypes.c_ulonglong), ("ullAvailVirtual", ctypes.c_ulonglong),
                ("ullAvailExtendedVirtual", ctypes.c_ulonglong),
            ]
        state = MEMORYSTATUSEX()
        state.dwLength = ctypes.sizeof(state)
        if not ctypes.windll.kernel32.GlobalMemoryStatusEx(ctypes.byref(state)):
            raise OSError("GlobalMemoryStatusEx failed")
        return int(state.ullAvailPhys), int(state.ullTotalPhys)

    if system == "Darwin":
        total = int(subprocess.check_output(["sysctl", "-n", "hw.memsize"], text=True).strip())
        output = subprocess.check_output(["vm_stat"], text=True)
        page_match = re.search(r"page size of (\d+) bytes", output)
        page_size = int(page_match.group(1)) if page_match else 4096
        counts = {}
        for line in output.splitlines():
            match = re.match(r"([^:]+):\s*([\d.]+)", line)
            if match:
                counts[match.group(1).strip().lower()] = int(float(match.group(2).replace(".", "")))
        # macOS reports page counts; count free, inactive, speculative and purgeable
        # pages as readily reclaimable. This is deliberately conservative.
        pages = sum(counts.get(k, 0) for k in (
            "pages free", "pages inactive", "pages speculative", "pages purgeable"
        ))
        return min(pages * page_size, total), total

    if Path("/proc/meminfo").exists():
        values = {}
        for line in Path("/proc/meminfo").read_text().splitlines():
            key, _, rest = line.partition(":")
            parts = rest.strip().split()
            if parts and parts[0].isdigit():
                values[key] = int(parts[0]) * 1024
        total = values.get("MemTotal", 0)
        available = values.get("MemAvailable", values.get("MemFree", 0))
        if total and available:
            return available, total

    # POSIX fallback.
    page = os.sysconf("SC_PAGE_SIZE")
    total = os.sysconf("SC_PHYS_PAGES") * page
    available = os.sysconf("SC_AVPHYS_PAGES") * page
    return available, total


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("model", type=Path)
    parser.add_argument("--requested-context", type=int, default=4096)
    parser.add_argument("--allow-low-memory", action="store_true")
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()

    model = args.model.expanduser().resolve()
    if not model.is_file():
        print(f"ERROR: model file does not exist: {model}", file=sys.stderr)
        return 2
    if args.requested_context < 512:
        print("ERROR: requested context must be at least 512.", file=sys.stderr)
        return 2

    try:
        available, total = available_memory()
    except Exception as exc:
        print(f"WARNING: could not read system memory ({exc}); using conservative defaults.", file=sys.stderr)
        available, total = 0, 0

    size = model.stat().st_size
    free_gib = available / GIB
    total_gib = total / GIB
    size_gib = size / GIB

    # Keep a hard floor for the OS, browser, drivers and the model server.
    # This is a guardrail, not a prediction of the model's complete working set.
    if available and available < int(2.5 * GIB) and not (args.allow_low_memory or os.getenv("LOCAL_AI_ALLOW_LOW_MEMORY") == "1"):
        print(
            f"BLOCKED: only {free_gib:.1f} GiB RAM is currently available (2.5 GiB minimum). "
            "Close other applications or set LOCAL_AI_ALLOW_LOW_MEMORY=1 to override at your own risk.",
            file=sys.stderr,
        )
        return 3

    if not available:
        recommended = min(args.requested_context, 2048)
    elif free_gib < 4:
        recommended = min(args.requested_context, 1024)
    elif free_gib < 6:
        recommended = min(args.requested_context, 2048)
    elif free_gib < 10:
        recommended = min(args.requested_context, 3072)
    else:
        recommended = min(args.requested_context, 4096)

    # A large mapped file can still work with offload and lazy loading, so do not
    # reject on file size alone. Flag it prominently for the user.
    risk = "high" if available and size > available * 1.25 else (
        "elevated" if available and size > available * 0.75 else "normal"
    )
    result = {
        "ok": True,
        "model": str(model),
        "model_size_gib": round(size_gib, 2),
        "available_ram_gib": round(free_gib, 2),
        "total_ram_gib": round(total_gib, 2),
        "recommended_context": recommended,
        "risk": risk,
        "guardrails": {
            "parallel": 1,
            "batch_size": 256,
            "ubatch_size": 128,
            "fit_target_mib": 1024,
            "fit": True,
            "moe_cache_fit": True,
            "lazy_mode": "auto",
        },
    }
    if args.json:
        print(json.dumps(result))
    else:
        print("AMD Local Engine — memory preflight")
        print(f"Model: {model.name} ({size_gib:.2f} GiB)")
        if total:
            print(f"RAM: {free_gib:.2f} GiB available / {total_gib:.2f} GiB total")
        print(f"Memory risk: {risk}")
        print(f"Safe starting context: {recommended}")
        print("Guardrails: 1 slot, batch 256, ubatch 128, automatic VRAM fit, 1 GiB GPU margin")
        if risk != "normal":
            print("WARNING: the model file is larger than currently available RAM. mmap/offload may still work,")
            print("but heavy paging can make the system unresponsive. Stop other memory-heavy apps first.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
