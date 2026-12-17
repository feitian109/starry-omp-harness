"""Compile probes and stage the guest suite in a disposable image."""

import os
import shutil
import subprocess as sp
import tempfile
from datetime import datetime
from pathlib import Path

from . import image, qemu, runner
from .config import CACHE, ROOT

TESTS = ROOT / "tests"
PROBES = ("probe_syscalls", "probe_pty")


def compile_probes(host: bool) -> Path:
    directory = CACHE / ("probes-host" if host else "probes")
    directory.mkdir(parents=True, exist_ok=True)
    choices = ("x86_64-linux-musl-gcc", "musl-gcc", "gcc")
    cc = next((name for name in choices if shutil.which(name)), None)
    if not cc:
        raise ValueError(f"No C compiler found: {choices}")
    static = not host or cc != "gcc"
    signature = cc + (" -static" if static else " dynamic")
    stamp = directory / ".compiler"
    with image.locked(directory / ".lock", wait=True):
        rebuild = not stamp.exists() or stamp.read_text().strip() != signature
        for name in PROBES:
            source = TESTS / "probes" / (name + ".c")
            dest = directory / name
            if (
                rebuild
                or not os.access(dest, os.X_OK)
                or source.stat().st_mtime_ns > dest.stat().st_mtime_ns
            ):
                flags = ["-pthread"] if name == "probe_syscalls" else []
                if static:
                    flags.append("-static")
                with tempfile.TemporaryDirectory(dir=directory) as tmp:
                    binary = Path(tmp) / name
                    sp.run(
                        [cc, "-Wall", "-Wextra", "-Werror", "-O2", *flags, source, "-o", binary],
                        check=True,
                    )
                    binary.chmod(0o755)
                    binary.replace(dest)
        stamp.write_text(signature + "\n")
    return directory


def baseline(probes: Path, results: Path) -> int:
    failed = False
    for name, args in (
        ("syscalls", ["--all"]),
        (
            "pty",
            [
                "--cols",
                "80",
                "--rows",
                "24",
                "--timeout-ms",
                "3000",
                "--",
                "/bin/sh",
                "-c",
                "echo pty_smoke_ok",
            ],
        ),
    ):
        result = sp.run(
            [probes / ("probe_" + name), *args], check=False, stdout=sp.PIPE, stderr=sp.STDOUT
        )
        (results / f"host_{name}.log").write_bytes(result.stdout)
        print(result.stdout.decode(errors="replace"), end="")
        failed |= result.returncode != 0
    return int(failed)


def stage(disk: Path, probes: Path):
    dest = "/opt/omp-tests"
    image.mkdirs(disk, "/opt", dest, dest + "/bin", dest + "/suites")
    for name in PROBES:
        image.install(disk, probes / name, f"{dest}/bin/{name}")
    with tempfile.TemporaryDirectory(dir=CACHE) as tmp:
        for script in [TESTS / "run-suite.sh", *sorted((TESTS / "suites").glob("*.sh"))]:
            src = Path(tmp) / script.name
            shutil.copyfile(script, src)
            src.chmod(0o755)
            image.install(disk, src, f"{dest}/{script.relative_to(TESTS)}")


def run(args) -> int:
    results = CACHE / "results" / datetime.now().strftime("%Y%m%d-%H%M%S-%f")
    results.mkdir(parents=True)
    host = args.command == "test-host"
    probes = compile_probes(host)
    if host:
        return baseline(probes, results)
    with image.disposable(api=args.with_api, testing=True) as disk:
        stage(disk, probes)
        return runner.run(
            qemu.template(args.accel),
            disk,
            results,
            suite=args.suite,
            with_api=args.with_api,
            timeout=args.timeout,
            boot_timeout=args.boot_timeout,
            quiet=args.quiet,
        )
