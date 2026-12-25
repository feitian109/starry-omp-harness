"""Shared QEMU configuration and xtask / direct QEMU invocation."""

import json
import shutil
import subprocess as sp
import sys
import tempfile
import tomllib
from pathlib import Path

from .config import CACHE, ROOT, Dev, workspace
from .image import development_disk, disposable, locked

ARTIFACT_ELF_PREFIX = "[axbuild] starry artifact elf="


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


def _load_interactive_config(
    accel: str, *, memory: str | None = None, cpus: int | None = None
) -> dict:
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
    return config


def _render_interactive(
    accel: str, *, memory: str | None = None, cpus: int | None = None
) -> str:
    config = _load_interactive_config(accel, memory=memory, cpus=cpus)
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


def _patch_rootfs_drive(arg: str, image: Path, *, persist: bool) -> str:
    parts = [part for part in arg.split(",") if not part.startswith("snapshot=")]
    replaced = False
    for index, part in enumerate(parts):
        if part.startswith("file="):
            parts[index] = f"file={image}"
            replaced = True
            break
    if not replaced:
        parts.append(f"file={image}")
    if not persist:
        parts.append("snapshot=on")
    return ",".join(parts)


def _direct_command_from_config(
    config: dict,
    image: Path,
    ovmf_code: Path,
    vars_fd: Path,
    esp_dir: Path,
    *,
    persist: bool = False,
) -> list[str]:
    for path in (image, ovmf_code, vars_fd, esp_dir):
        if "," in str(path):
            raise ValueError(f"QEMU path cannot contain commas: {path}")
    root = str(workspace())
    args: list[str] = []
    patched_rootfs = False
    for item in config["args"]:
        expanded = item.replace("${workspace}", root)
        if not patched_rootfs and "id=disk0" in expanded.split(","):
            expanded = _patch_rootfs_drive(expanded, image, persist=persist)
            patched_rootfs = True
        args.append(expanded)
    if not patched_rootfs:
        raise ValueError("QEMU template is missing the id=disk0 rootfs drive")
    args.extend(
        [
            "-drive",
            f"if=pflash,format=raw,unit=0,readonly=on,file={ovmf_code}",
            "-drive",
            f"if=pflash,format=raw,unit=1,file={vars_fd}",
            "-drive",
            f"format=raw,file=fat:rw:{esp_dir}",
        ]
    )
    return ["qemu-system-x86_64", *args]


def direct_command(
    accel: str,
    image: Path,
    ovmf_code: Path,
    vars_fd: Path,
    esp_dir: Path,
    *,
    memory: str | None = None,
    cpus: int | None = None,
    persist: bool = False,
) -> list[str]:
    config = _load_interactive_config(accel, memory=memory, cpus=cpus)
    return _direct_command_from_config(
        config, image, ovmf_code, vars_fd, esp_dir, persist=persist
    )


def build_kernel(*, cpus: int | None = None) -> Path:
    cmd = ["cargo", "xtask", "starry", "build", "--arch", "x86_64"]
    if cpus is not None:
        cmd.extend(["--smp", str(cpus)])
    elf: Path | None = None
    with sp.Popen(cmd, cwd=workspace(), stdout=sp.PIPE, text=True) as proc:
        assert proc.stdout is not None
        for line in proc.stdout:
            sys.stdout.write(line)
            sys.stdout.flush()
            if line.startswith(ARTIFACT_ELF_PREFIX):
                elf = Path(line.removeprefix(ARTIFACT_ELF_PREFIX).strip())
        code = proc.wait()
    if code != 0:
        raise sp.CalledProcessError(code, cmd)
    if elf is None:
        elf = workspace() / "target/x86_64-unknown-none/release/starryos"
    if not elf.is_file():
        raise FileNotFoundError(f"Built StarryOS ELF not found: {elf}")
    return elf


def ovmf_paths() -> tuple[Path, Path]:
    cmd = ["cargo", "xtask", "ovmf", "--arch", "x86_64"]
    output = sp.check_output(cmd, cwd=workspace(), text=True)
    for line in reversed(output.splitlines()):
        stripped = line.strip()
        if stripped.startswith("{"):
            data = json.loads(stripped)
            return Path(data["code"]), Path(data["vars"])
    raise ValueError("cargo xtask ovmf did not emit JSON firmware paths")


def stage_uefi(elf: Path, vars_template: Path, tmp: Path) -> tuple[Path, Path]:
    objcopy = shutil.which("rust-objcopy") or shutil.which("llvm-objcopy") or shutil.which("objcopy")
    if objcopy is None:
        raise FileNotFoundError("rust-objcopy / llvm-objcopy / objcopy is required for direct QEMU")
    esp_dir = tmp / "esp"
    boot_dir = esp_dir / "EFI" / "BOOT"
    boot_dir.mkdir(parents=True, exist_ok=True)
    boot_efi = boot_dir / "BOOTX64.EFI"
    sp.run([objcopy, "--strip-all", "-O", "binary", elf, boot_efi], check=True)
    vars_fd = tmp / "vars.fd"
    shutil.copyfile(vars_template, vars_fd)
    return vars_fd, esp_dir


def _prepare_direct(
    accel: str,
    tmp: Path,
    *,
    memory: str | None = None,
    cpus: int | None = None,
) -> tuple[dict, Path, Path, Path]:
    config = _load_interactive_config(accel, memory=memory, cpus=cpus)
    args = config["args"]
    smp = cpus if cpus is not None else int(args[args.index("-smp") + 1])
    elf = build_kernel(cpus=smp)
    ovmf_code, ovmf_vars = ovmf_paths()
    vars_fd, esp_dir = stage_uefi(elf, ovmf_vars, tmp)
    return config, ovmf_code, vars_fd, esp_dir


def _exec_direct(
    config: dict,
    image: Path,
    ovmf_code: Path,
    vars_fd: Path,
    esp_dir: Path,
    *,
    persist: bool = False,
    pass_fds: tuple[int, ...] = (),
):
    cmd = _direct_command_from_config(
        config, image, ovmf_code, vars_fd, esp_dir, persist=persist
    )
    print("Runner: direct (press Ctrl-A then X to exit QEMU)", flush=True)
    sp.run(cmd, cwd=workspace(), pass_fds=pass_fds, check=True)


def run(runner: str = "direct"):
    CACHE.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=CACHE, prefix=".work.") as tmp:
        tmp_dir = Path(tmp)
        if runner == "direct":
            # Build kernel and stage UEFI before disposable() allocates /dev/shm
            # so rustc/lld and the in-memory rootfs copy do not compete for RAM.
            config, ovmf_code, vars_fd, esp_dir = _prepare_direct("auto", tmp_dir)
            with disposable(api=True) as image:
                _exec_direct(config, image, ovmf_code, vars_fd, esp_dir, persist=False)
            return
        with disposable(api=True) as image:
            print("Runner: xtask", flush=True)
            config = tmp_dir / "qemu.toml"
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
                tmp_dir = Path(tmp)
                if dev.runner == "direct":
                    config, ovmf_code, vars_fd, esp_dir = _prepare_direct(
                        dev.accel, tmp_dir, memory=dev.memory, cpus=dev.cpus
                    )
                    _exec_direct(
                        config,
                        image,
                        ovmf_code,
                        vars_fd,
                        esp_dir,
                        persist=True,
                        pass_fds=(lock.fileno(),),
                    )
                    return
                print("Runner: xtask", flush=True)
                config = tmp_dir / "qemu.toml"
                config.write_text(configured(dev))
                sp.run(
                    command(config, image, dev=dev),
                    cwd=workspace(),
                    pass_fds=(lock.fileno(),),
                    check=True,
                )
