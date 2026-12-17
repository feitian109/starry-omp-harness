"""Host-side QEMU batch test runner for starry-omp-harness."""

import datetime
import fcntl
import json
import os
import pty
import re
import select
import shlex
import signal
import struct
import subprocess
import sys
import termios
import time
from pathlib import Path

from .config import workspace
from .qemu import command

ANSI_RE = re.compile(r"\x1b(?:\][^\x07\x1b]*(?:\x07|\x1b\\)|\[[0-9;?]*[ -/]*[@-~]|[@-Z\\-_])")
PANIC_RE = re.compile(r"\bpanic(?:ked)?\b", re.IGNORECASE)
PROMPT_RE = re.compile(r"(?:^|\n)(?:[^\n]{0,80}?)(?:/ # |~ # |root@[^\n#]*# |# )$")
SENTINEL_PREFIX = "@@OMP_TEST|"


def strip_ansi(text: str) -> str:
    cleaned = ANSI_RE.sub("", text)
    return cleaned.replace("\r\n", "\n").replace("\r", "\n")


def set_pty_size(fd: int, rows: int = 40, cols: int = 160) -> None:
    try:
        winsize = struct.pack("HHHH", rows, cols, 0, 0)
        fcntl.ioctl(fd, termios.TIOCSWINSZ, winsize)
    except OSError:
        pass


def terminate_process_group(proc: subprocess.Popen, grace_sec: float = 2.0) -> None:
    if proc.poll() is not None:
        return
    try:
        pgid = os.getpgid(proc.pid)
    except OSError:
        pgid = None

    if pgid is not None:
        try:
            os.killpg(pgid, signal.SIGTERM)
        except OSError:
            pass
    else:
        try:
            proc.terminate()
        except OSError:
            pass

    deadline = time.monotonic() + grace_sec
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            return
        time.sleep(0.05)

    if pgid is not None:
        try:
            os.killpg(pgid, signal.SIGKILL)
        except OSError:
            pass
    else:
        try:
            proc.kill()
        except OSError:
            pass

    try:
        proc.wait(timeout=2.0)
    except subprocess.TimeoutExpired:
        pass


def print_summary_table(summary: dict) -> None:
    print("\n=== StarryOS OMP Test Summary ===")
    results = summary["results"]
    if results:
        suite_w = max(5, max(len(r["suite"]) for r in results))
        id_w = max(4, max(len(r["id"]) for r in results))
        print(f"{'SUITE':<{suite_w}}  {'CASE':<{id_w}}  {'STATUS':<6}  DETAIL")
        print(f"{'-' * suite_w}  {'-' * id_w}  {'-' * 6}  {'-' * 32}")
        for r in results:
            print(f"{r['suite']:<{suite_w}}  {r['id']:<{id_w}}  {r['status']:<6}  {r['detail']}")
    else:
        print("(no @@OMP_TEST|RESULT entries recorded)")

    counts = summary["counts"]
    print(
        f"\nTotals: PASS={counts['PASS']} WARN={counts['WARN']} SKIP={counts.get('SKIP', 0)} FAIL={counts['FAIL']} "
        f"(total={counts['total']}) | duration={summary['duration_sec']:.2f}s"
    )
    if summary["panic_detected"]:
        print(f"PANIC DETECTED: {summary['panic_line']}")
    if summary["timed_out"]:
        print(f"TIMED OUT during phase: {summary['timeout_phase']}")
    print(f"Logs: {summary['logs']['clean']}")
    print(f"Summary JSON: {summary['logs']['summary_json']}")


def run(
    config: Path,
    image: Path,
    result_dir: Path,
    *,
    suite: str,
    with_api: bool,
    timeout: float,
    boot_timeout: float,
    quiet: bool = False,
) -> int:
    result_dir.mkdir(parents=True, exist_ok=True)
    raw_log_path = result_dir / "raw.log"
    clean_log_path = result_dir / "clean.log"
    summary_json_path = result_dir / "summary.json"

    cmd = command(config, image)

    master_fd, slave_fd = pty.openpty()
    set_pty_size(master_fd)

    started_dt = datetime.datetime.now(datetime.UTC)
    start_mono = time.monotonic()

    proc = subprocess.Popen(
        cmd,
        cwd=workspace(),
        stdin=slave_fd,
        stdout=slave_fd,
        stderr=slave_fd,
        start_new_session=True,
        close_fds=True,
    )
    os.close(slave_fd)

    interrupted = False

    def _handle_sig(_signum: int, _frame: object) -> None:
        nonlocal interrupted
        interrupted = True
        terminate_process_group(proc)

    old_sigint = signal.signal(signal.SIGINT, _handle_sig)
    old_sigterm = signal.signal(signal.SIGTERM, _handle_sig)

    results: list[dict] = []
    suite_results: dict[str, int] = {}
    all_done = False
    all_done_rc: int | None = None
    panic_detected = False
    panic_line: str | None = None
    timed_out = False
    timeout_phase: str | None = None
    boot_time_sec: float | None = None
    command_sent = False

    line_buf = ""
    tail_buf = ""
    last_rx_mono = start_mono
    last_heartbeat_mono = start_mono
    boot_deadline = start_mono + boot_timeout
    total_deadline = start_mono + timeout

    def process_line(line: str) -> None:
        nonlocal all_done, all_done_rc, panic_detected, panic_line, boot_deadline, total_deadline
        stripped = line.strip()
        if not stripped:
            return
        if "[axbuild] cargo build" in stripped and " done " in stripped and not command_sent:
            now = time.monotonic()
            boot_deadline = now + boot_timeout
            total_deadline = now + timeout
            return
        if stripped.startswith(SENTINEL_PREFIX):
            parts = stripped.split("|", 5)
            kind = parts[1] if len(parts) > 1 else ""
            if kind == "RESULT" and len(parts) >= 6:
                results.append(
                    {
                        "suite": parts[2],
                        "id": parts[3],
                        "status": parts[4].upper(),
                        "detail": parts[5],
                    }
                )
            elif kind == "SUITE_DONE" and len(parts) >= 4:
                try:
                    suite_results[parts[2]] = int(parts[3].strip())
                except ValueError:
                    suite_results[parts[2]] = 1
            elif kind == "ALL_DONE" and len(parts) >= 3:
                all_done = True
                try:
                    all_done_rc = int(parts[2].strip())
                except ValueError:
                    all_done_rc = 1
            return

        if PANIC_RE.search(stripped):
            panic_detected = True
            panic_line = stripped

    try:
        with (
            open(raw_log_path, "wb") as raw_f,
            open(clean_log_path, "w", encoding="utf-8") as clean_f,
        ):
            while True:
                now = time.monotonic()
                if interrupted:
                    break
                if now >= total_deadline:
                    timed_out = True
                    timeout_phase = "run" if command_sent else "boot"
                    break
                if not command_sent and now >= boot_deadline:
                    timed_out = True
                    timeout_phase = "boot"
                    break

                if (
                    not command_sent
                    and now - last_heartbeat_mono >= 4
                    and now - last_rx_mono >= 1.5
                ):
                    try:
                        os.write(master_fd, b"\n")
                    except OSError:
                        pass
                    last_heartbeat_mono = now

                remaining = total_deadline - now
                if not command_sent:
                    remaining = min(remaining, boot_deadline - now)
                wait_slice = max(0.05, min(0.25, remaining))

                rlist, _, _ = select.select([master_fd], [], [], wait_slice)
                if rlist:
                    try:
                        chunk = os.read(master_fd, 4096)
                    except OSError:
                        chunk = b""
                    if not chunk:
                        break
                    last_rx_mono = time.monotonic()
                    raw_f.write(chunk)
                    raw_f.flush()

                    text = chunk.decode("utf-8", errors="replace")
                    if not quiet:
                        sys.stdout.write(text)
                        sys.stdout.flush()

                    clean_chunk = strip_ansi(text)
                    clean_f.write(clean_chunk)
                    clean_f.flush()

                    line_buf += clean_chunk
                    tail_buf = (tail_buf + clean_chunk)[-512:]

                    while "\n" in line_buf:
                        line, line_buf = line_buf.split("\n", 1)
                        process_line(line)
                        if panic_detected or all_done:
                            break

                    if panic_detected:
                        break

                    if not command_sent and PROMPT_RE.search(tail_buf):
                        command_sent = True
                        boot_time_sec = round(time.monotonic() - start_mono, 3)
                        api_flag = " --with-api" if with_api else ""
                        guest_cmd = (
                            f"sh /opt/omp-tests/run-suite.sh{api_flag} {shlex.quote(suite)}\n"
                        )
                        try:
                            os.write(master_fd, guest_cmd.encode("utf-8"))
                        except OSError:
                            break

                    if all_done:
                        try:
                            os.write(master_fd, b"poweroff\n")
                        except OSError:
                            pass
                        time.sleep(0.5)
                        break

                if proc.poll() is not None:
                    # Drain any remaining buffered bytes after process exit.
                    while True:
                        r2, _, _ = select.select([master_fd], [], [], 0.05)
                        if not r2:
                            break
                        try:
                            chunk = os.read(master_fd, 4096)
                        except OSError:
                            break
                        if not chunk:
                            break
                        raw_f.write(chunk)
                        clean_chunk = strip_ansi(chunk.decode("utf-8", errors="replace"))
                        clean_f.write(clean_chunk)
                        line_buf += clean_chunk
                        while "\n" in line_buf:
                            line, line_buf = line_buf.split("\n", 1)
                            process_line(line)
                    break

            if line_buf.strip():
                process_line(line_buf)
    finally:
        terminate_process_group(proc)
        try:
            os.close(master_fd)
        except OSError:
            pass
        signal.signal(signal.SIGINT, old_sigint)
        signal.signal(signal.SIGTERM, old_sigterm)

    finished_dt = datetime.datetime.now(datetime.UTC)
    duration_sec = round(time.monotonic() - start_mono, 3)

    counts = {
        "PASS": sum(1 for r in results if r["status"] == "PASS"),
        "WARN": sum(1 for r in results if r["status"] == "WARN"),
        "SKIP": sum(1 for r in results if r["status"] == "SKIP"),
        "FAIL": sum(1 for r in results if r["status"] == "FAIL"),
        "total": len(results),
    }

    suite_nonzero = any(rc != 0 for rc in suite_results.values())
    if interrupted:
        exit_code = 130
    elif panic_detected:
        exit_code = 2
    elif timed_out:
        exit_code = 124
    elif (not all_done) or (all_done_rc != 0) or suite_nonzero or counts["FAIL"] > 0:
        exit_code = 1
    else:
        exit_code = 0

    summary = {
        "started_at": started_dt.isoformat(),
        "finished_at": finished_dt.isoformat(),
        "duration_sec": duration_sec,
        "boot_time_sec": boot_time_sec,
        "suites_arg": suite,
        "qemu_config": str(config),
        "rootfs": str(image),
        "command_sent": command_sent,
        "all_done": all_done,
        "all_done_rc": all_done_rc,
        "panic_detected": panic_detected,
        "panic_line": panic_line,
        "timed_out": timed_out,
        "timeout_phase": timeout_phase,
        "interrupted": interrupted,
        "counts": counts,
        "suite_results": suite_results,
        "results": results,
        "logs": {
            "raw": str(raw_log_path),
            "clean": str(clean_log_path),
            "summary_json": str(summary_json_path),
        },
        "exit_code": exit_code,
    }

    with open(summary_json_path, "w", encoding="utf-8") as sf:
        json.dump(summary, sf, indent=2, ensure_ascii=False)
        sf.write("\n")

    print_summary_table(summary)
    return exit_code
