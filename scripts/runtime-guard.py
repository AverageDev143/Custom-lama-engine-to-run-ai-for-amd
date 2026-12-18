#!/usr/bin/env python3
"""Supervise llama-server and stop it before system RAM reaches unsafe limits."""
from __future__ import annotations

import argparse
import datetime as dt
import importlib.util
import os
import signal
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
PREFLIGHT_PATH = SCRIPT_DIR / "preflight-model.py"
SPEC = importlib.util.spec_from_file_location("preflight_model", PREFLIGHT_PATH)
if SPEC is None or SPEC.loader is None:
    raise RuntimeError("Cannot load preflight-model.py")
preflight = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(preflight)


def log(message: str) -> None:
    stamp = dt.datetime.now().astimezone().isoformat(timespec="seconds")
    print(f"[runtime-guard {stamp}] {message}", flush=True)


def process_rss_bytes(pid: int) -> int | None:
    if sys.platform == "win32":
        import ctypes
        from ctypes import wintypes

        class PROCESS_MEMORY_COUNTERS(ctypes.Structure):
            _fields_ = [
                ("cb", wintypes.DWORD),
                ("PageFaultCount", wintypes.DWORD),
                ("PeakWorkingSetSize", ctypes.c_size_t),
                ("WorkingSetSize", ctypes.c_size_t),
                ("QuotaPeakPagedPoolUsage", ctypes.c_size_t),
                ("QuotaPagedPoolUsage", ctypes.c_size_t),
                ("QuotaPeakNonPagedPoolUsage", ctypes.c_size_t),
                ("QuotaNonPagedPoolUsage", ctypes.c_size_t),
                ("PagefileUsage", ctypes.c_size_t),
                ("PeakPagefileUsage", ctypes.c_size_t),
            ]

        PROCESS_QUERY_INFORMATION = 0x0400
        PROCESS_VM_READ = 0x0010
        handle = ctypes.windll.kernel32.OpenProcess(
            PROCESS_QUERY_INFORMATION | PROCESS_VM_READ, False, pid
        )
        if not handle:
            return None
        try:
            counters = PROCESS_MEMORY_COUNTERS()
            counters.cb = ctypes.sizeof(counters)
            ok = ctypes.windll.psapi.GetProcessMemoryInfo(
                handle, ctypes.byref(counters), counters.cb
            )
            return int(counters.WorkingSetSize) if ok else None
        finally:
            ctypes.windll.kernel32.CloseHandle(handle)

    status = Path(f"/proc/{pid}/status")
    if status.exists():
        try:
            for line in status.read_text().splitlines():
                if line.startswith("VmRSS:"):
                    return int(line.split()[1]) * 1024
        except (OSError, ValueError, IndexError):
            return None

    try:
        value = subprocess.check_output(
            ["ps", "-o", "rss=", "-p", str(pid)],
            text=True, stderr=subprocess.DEVNULL, timeout=2
        ).strip()
        return int(value) * 1024 if value else None
    except (OSError, subprocess.SubprocessError, ValueError):
        return None


def health_ready(url: str) -> bool:
    try:
        with urllib.request.urlopen(url, timeout=0.5) as response:
            return response.status == 200
    except (OSError, urllib.error.URLError):
        return False


def stop_process(proc: subprocess.Popen, label: str) -> None:
    if proc.poll() is not None:
        return
    log(f"Stopping {label} gracefully.")
    try:
        if os.name == "nt":
            proc.terminate()
        else:
            os.killpg(proc.pid, signal.SIGTERM)
        proc.wait(timeout=6)
    except (OSError, subprocess.TimeoutExpired):
        log(f"{label} did not exit cleanly; forcing termination.")
        try:
            if os.name == "nt":
                subprocess.run(
                    ["taskkill", "/PID", str(proc.pid), "/T", "/F"],
                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                    check=False, timeout=5
                )
            else:
                os.killpg(proc.pid, signal.SIGKILL)
        except (OSError, subprocess.SubprocessError):
            proc.kill()
        try:
            proc.wait(timeout=3)
        except subprocess.TimeoutExpired:
            pass


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--load-free-mib", type=int, default=int(os.getenv("LOCAL_AI_MIN_FREE_RAM_LOAD_MIB", "3072")))
    parser.add_argument("--run-free-mib", type=int, default=int(os.getenv("LOCAL_AI_MIN_FREE_RAM_RUN_MIB", "2048")))
    parser.add_argument("--poll-seconds", type=float, default=1.0)
    parser.add_argument("--health-url", default="http://127.0.0.1:9931/health")
    parser.add_argument("--gateway-script", type=Path)
    parser.add_argument("--gateway-port", type=int, default=9932)
    parser.add_argument("--context-tokens", type=int, default=4096)
    parser.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()

    command = args.command[1:] if args.command and args.command[0] == "--" else args.command
    if not command:
        parser.error("provide the server command after --")
    if args.load_free_mib < 512 or args.run_free_mib < 512:
        parser.error("RAM thresholds must be at least 512 MiB")
    if args.run_free_mib > args.load_free_mib:
        parser.error("run threshold cannot exceed loading threshold")

    creationflags = subprocess.CREATE_NEW_PROCESS_GROUP if os.name == "nt" else 0
    server = subprocess.Popen(
        command,
        creationflags=creationflags,
        start_new_session=(os.name != "nt"),
    )
    gateway = None
    phase = "loading"
    log(f"Started model server PID {server.pid}; monitoring every {args.poll_seconds:g}s.")
    log(f"RAM stop thresholds: loading={args.load_free_mib} MiB, running={args.run_free_mib} MiB.")
    last_status = 0.0

    try:
        while server.poll() is None:
            try:
                available, total = preflight.available_memory()
            except Exception as exc:
                log(f"Cannot read RAM telemetry ({exc}); stopping server rather than running unmonitored.")
                stop_process(server, "model server")
                return 20

            ready = health_ready(args.health_url)
            if ready and phase == "loading":
                phase = "running"
                log("Model health endpoint is ready; switching to running threshold.")
                if args.gateway_script:
                    gateway_command = [
                        sys.executable, str(args.gateway_script),
                        "--upstream", args.health_url.rsplit("/health", 1)[0],
                        "--port", str(args.gateway_port),
                        "--context-tokens", str(args.context_tokens),
                    ]
                    gateway = subprocess.Popen(
                        gateway_command,
                        creationflags=creationflags,
                        start_new_session=(os.name != "nt"),
                    )
                    time.sleep(0.25)
                    if gateway.poll() is not None:
                        log("Context gateway failed to start; stopping model server.")
                        stop_process(server, "model server")
                        return 21
                    log(f"Context compaction gateway listening at http://127.0.0.1:{args.gateway_port}/v1.")
            threshold = args.load_free_mib if phase == "loading" else args.run_free_mib
            free_mib = available / (1024 * 1024)
            rss = process_rss_bytes(server.pid)
            rss_mib = rss / (1024 * 1024) if rss is not None else None
            total_mib = total / (1024 * 1024)
            log_line = f"phase={phase} free_ram={free_mib:.0f}MiB/{total_mib:.0f}MiB"
            if rss_mib is not None:
                log_line += f" server_rss={rss_mib:.0f}MiB"
            now = time.monotonic()
            if now - last_status >= 10:
                log(log_line)
                last_status = now
            if free_mib < threshold:
                log(f"SAFETY TRIP: {log_line}; minimum={threshold}MiB. Stopping model before memory pressure worsens.")
                stop_process(server, "model server")
                if gateway:
                    stop_process(gateway, "context gateway")
                return 30
            if gateway and gateway.poll() is not None:
                log("Context gateway exited unexpectedly; stopping model server to avoid silently bypassing compaction.")
                stop_process(server, "model server")
                return 22
            time.sleep(max(0.25, args.poll_seconds))
    except KeyboardInterrupt:
        log("Ctrl+C received.")
    finally:
        if gateway:
            stop_process(gateway, "context gateway")
        stop_process(server, "model server")

    return server.returncode or 0


if __name__ == "__main__":
    raise SystemExit(main())
