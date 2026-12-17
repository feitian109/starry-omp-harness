"""Keep shared, disposable and persistent ext4 disks separate."""

import fcntl
import hashlib
import os
import shutil
import subprocess as sp
import tempfile
from contextlib import contextmanager
from pathlib import Path

from . import omp
from .config import CACHE, ENV, Dev, workspace


@contextmanager
def locked(path: Path, *, wait=False):
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | (0 if wait else fcntl.LOCK_NB))
        except BlockingIOError:
            raise ValueError(f"Environment is busy: {path.parent}") from None
        yield lock


def copy_disk(src: Path, dest: Path):
    sp.run(["cp", "--reflink=auto", "--sparse=always", src, dest], check=True)


def grow(image: Path, size: int):
    current = image.stat().st_size
    if size < current:
        raise ValueError("Refusing to shrink a disk")
    # e2fsck returns 1 for successful corrections.
    result = sp.run(["e2fsck", "-fp", image], check=False)
    if result.returncode != 1:
        result.check_returncode()
    if size > current:
        os.truncate(image, size)
        sp.run(["resize2fs", image], check=True)
        sp.run(["e2fsck", "-fn", image], check=True)


def mkdirs(image: Path, *directories: str):
    for directory in directories:
        sp.run(
            ["debugfs", "-w", "-R", f"mkdir {directory}", image],
            check=True,
            stdout=sp.DEVNULL,
            stderr=sp.DEVNULL,
        )


def install(image: Path, src: Path, dest: str):
    # debugfs can return success after a failed write. Compare the guest bytes.
    with src.open("rb") as stream:
        source = f"/proc/{os.getpid()}/fd/{stream.fileno()}"
        sp.run(
            ["debugfs", "-w", "-R", f"write {source} {dest}", image], stdout=sp.DEVNULL, check=True
        )
        with sp.Popen(["debugfs", "-R", f"cat {dest}", image], stdout=sp.PIPE) as read:
            sp.run(["cmp", "-s", source, "-"], stdin=read.stdout, check=True)
            if read.wait():
                raise ValueError(f"Failed to verify {dest}")


def prepare() -> Path:
    root = workspace()
    with locked(CACHE / "prepare.lock", wait=True):
        output = sp.check_output(
            ["cargo", "xtask", "starry", "rootfs", "--arch", "x86_64"], cwd=root, text=True
        )
        prefix = "rootfs ready at "
        paths = [line[len(prefix) :] for line in output.splitlines() if line.startswith(prefix)]
        if not paths or not (base := Path(paths[-1])).is_absolute() or not base.is_file():
            raise ValueError("xtask did not report an existing absolute rootfs path")
        binary = omp.binary()
        # Preserve the original shell cache identity byte for byte.
        key = hashlib.sha256(f"{root}\0{base}\0{omp.SHA}".encode()).hexdigest()
        image = CACHE / f"starry-{key}.img"
        if not image.exists() or base.stat().st_mtime_ns > image.stat().st_mtime_ns:
            with tempfile.TemporaryDirectory(dir=CACHE) as tmp:
                staged = Path(tmp) / "rootfs.img"
                copy_disk(base, staged)
                binary.chmod(0o755)
                install(staged, binary, "/usr/bin/omp")
                staged.replace(image)
        return image


@contextmanager
def anonymous():
    if sp.check_output(["stat", "-f", "-c", "%T", "/dev/shm"], text=True).strip() != "tmpfs":
        raise ValueError("API configuration requires tmpfs at /dev/shm")
    with tempfile.TemporaryFile(dir="/dev/shm") as stream:
        yield Path(f"/proc/{os.getpid()}/fd/{stream.fileno()}")


def inject(image: Path):
    files = omp.provider()
    directory = "/root/.omp/agent"
    mkdirs(image, "/root/.omp", directory)
    for name, data in files.items():
        with anonymous() as yaml:
            yaml.write_bytes(data)
            install(image, yaml, f"{directory}/{name}")


@contextmanager
def disposable(*, api: bool, testing=False):
    base = prepare()
    if api and ENV.exists():
        if shutil.disk_usage("/dev/shm").free < base.stat().st_blocks * 512 + (16 << 20):
            raise ValueError("Insufficient /dev/shm space; free space or increase the tmpfs size")
        with anonymous() as image:
            copy_disk(base, image)
            inject(image)
            yield image
    elif testing:
        with tempfile.TemporaryDirectory(dir=CACHE) as tmp:
            image = Path(tmp) / "rootfs.img"
            copy_disk(base, image)
            if shutil.which("e2fsck") and shutil.which("resize2fs"):
                grow(image, image.stat().st_size + (512 << 20))
            yield image
    else:
        yield base


def development_disk(dev: Dev, action: str) -> Path:
    """Caller holds vm.lock until QEMU exits. Publish only verified copies."""
    image = dev.directory / "rootfs.img"
    if image.is_symlink():
        raise ValueError(f"Refusing symlink: {image}")
    if image.exists():
        if (
            not image.is_file()
            or sp.run(
                ["dumpe2fs", "-h", image], check=False, stdout=sp.DEVNULL, stderr=sp.DEVNULL
            ).returncode
        ):
            raise ValueError(f"Invalid disk: {image}")
        if action != "resize":
            return image
        if dev.size <= image.stat().st_size:
            raise ValueError("DISK must exceed the current capacity")
        source = image
    else:
        if action in ("info", "resize"):
            raise ValueError(f"No development disk: {image}")
        source = prepare()
    with tempfile.TemporaryDirectory(dir=dev.directory, prefix=".work.") as tmp:
        staged = Path(tmp) / "rootfs.img"
        copy_disk(source, staged)
        grow(staged, dev.size)
        if action != "resize" and dev.api and ENV.exists():
            inject(staged)
        staged.replace(image)
    return image
