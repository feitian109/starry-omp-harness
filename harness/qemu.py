"""Shared QEMU configuration and xtask invocation."""

import json
import subprocess as sp
import tempfile
import tomllib
from pathlib import Path

from .config import CACHE, ROOT, Dev, workspace
from .image import development_disk, disposable, locked


def template(accel: str) -> Path:
    if accel == "auto":
        try:
            probe = sp.run(
                [
                    "qemu-system-x86_64",
                    "-machine",
                    "q35,accel=kvm",
                    "-cpu",
                    "host",
                    "-S",
                    "-nodefaults",
                    "-display",
                    "none",
                    "-monitor",
                    "stdio",
                ],
                check=False,
                input=b"quit\n",
                timeout=5,
                capture_output=True,
            )
            accel = "kvm" if probe.returncode == 0 else "tcg"
        except sp.TimeoutExpired:
            accel = "tcg"
    print(f"QEMU: {accel}", flush=True)
    return ROOT / "configs" / f"qemu-{accel}-x86_64.toml"


def _render_interactive(
    accel: str, *, memory: str | None = None, cpus: int | None = None
) -> str:
    with template(accel).open("rb") as stream:
        config = tomllib.load(stream)
    args = config["args"]
    for flag, value in (
        ("-m", memory),
        ("-smp", None if cpus is None else str(cpus)),
    ):
        if value is not None:
            args[args.index(flag) + 1] = value
    # Interactive shells (especially OMP rendering Rust source/docs) frequently
    # emit the literal word "panic". Keep fail_regex in templates for automated
    # `make test` runs, but clear it to [] here (ostool requires the field to be
    # present) so ostool does not kill QEMU mid-frame.
    config["fail_regex"] = []
    # The templates contain only flat arrays of strings and booleans.
    return "".join(
        f"{key} = {json.dumps(value, ensure_ascii=False)}\n" for key, value in config.items()
    )


def interactive(accel: str = "auto") -> str:
    return _render_interactive(accel)


def configured(dev: Dev) -> str:
    return _render_interactive(dev.accel, memory=dev.memory, cpus=dev.cpus)


def command(config: Path, image: Path, *, dev: Dev | None = None) -> list[str | Path]:
    args = [
        "cargo",
        "xtask",
        "starry",
        "qemu",
        "--arch",
        "x86_64",
        "--qemu-config",
        config,
        "--rootfs",
        image,
    ]
    if dev is not None:
        args.extend(["--smp", str(dev.cpus), "--rootfs-write-policy", "persist"])
    else:
        args.extend(["--rootfs-write-policy", "discard"])
    return args


def run():
    CACHE.mkdir(parents=True, exist_ok=True)
    with (
        disposable(api=True) as image,
        tempfile.TemporaryDirectory(dir=CACHE, prefix=".work.") as tmp,
    ):
        config = Path(tmp) / "qemu.toml"
        config.write_text(interactive("auto"))
        sp.run(command(config, image), cwd=workspace(), check=True)


def develop(dev: Dev, action: str):
    with locked(dev.directory / "vm.lock") as lock:
        image = development_disk(dev, action)
        stat = image.stat()
        print(
            f"Environment: {dev.name}\nDisk: {image}\nCapacity: {stat.st_size / 2**30:g} GiB\n"
            f"Allocated: {stat.st_blocks / 2**21:.2f} GiB",
            flush=True,
        )
        if action == "run":
            with tempfile.TemporaryDirectory(dir=dev.directory, prefix=".work.") as tmp:
                config = Path(tmp) / "qemu.toml"
                config.write_text(configured(dev))
                sp.run(
                    command(config, image, dev=dev),
                    cwd=workspace(),
                    pass_fds=(lock.fileno(),),
                    check=True,
                )
