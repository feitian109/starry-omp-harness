"""Resolve workspace paths and strictly parse local data files."""

import os
import re
from dataclasses import dataclass
from pathlib import Path

try:
    import tomllib
except ImportError:
    raise SystemExit("starry-omp-harness requires Python 3.11 or newer") from None

ROOT = Path(__file__).resolve().parents[1]
CACHE = ROOT / ".cache"
ENV = ROOT / ".env"
FIELDS = {
    "vm.name": "NAME",
    "vm.memory": "MEM",
    "vm.cpus": "SMP",
    "vm.accel": "ACCEL",
    "vm.runner": "RUNNER",
    "disk.size": "DISK",
    "disk.directory": "DIR",
    "omp.inject_api": "API",
}


def workspace() -> Path:
    return Path(os.environ.get("TGOSKITS_ROOT") or ROOT.parent).resolve()


def assignments(path: Path, keys: set[str]) -> dict[str, str]:
    values = {}
    for line in path.read_text().splitlines():
        if not line or line.startswith("#"):
            continue
        key, sep, value = line.partition("=")
        if not sep or key not in keys or not value:
            raise ValueError(f"Invalid setting in {path.name}")
        values[key] = value
    return values


def read_toml(path: Path) -> dict[str, str]:
    values = {}
    with path.open("rb") as stream:
        data = tomllib.load(stream)
    for section, entries in data.items():
        if section not in {"vm", "disk", "omp"} or not isinstance(entries, dict):
            raise ValueError(f"Invalid section in {path.name}: {section}")
        for key, value in entries.items():
            field = FIELDS.get(f"{section}.{key}")
            expected = {"SMP": int, "API": bool}.get(field, str)
            if not field or type(value) is not expected:
                raise ValueError(f"Invalid setting in {path.name}: {section}.{key}")
            values[field] = str(value).lower() if expected is bool else str(value)
    return values


@dataclass(frozen=True)
class Dev:
    directory: Path
    name: str
    size: int
    memory: str
    cpus: int
    accel: str
    api: bool
    runner: str = "direct"


def runner_mode(override: str | None = None) -> str:
    value = override if override is not None else os.environ.get("DEV_RUNNER", "direct")
    if value not in {"direct", "xtask"}:
        raise ValueError("Invalid RUNNER (expected direct or xtask)")
    return value


def development(overrides: dict[str, str], root: Path = ROOT) -> Dev:
    values = read_toml(root / ".dev.toml.example")
    local = root / ".dev.toml"
    if local.exists():
        values.update(read_toml(local))
    for key in values:
        values[key] = os.environ.get("DEV_" + key, values[key])
    values.update(overrides)
    patterns = {
        "NAME": r"[A-Za-z0-9][A-Za-z0-9._-]*",
        "DIR": r"[^,\n]+",
        "DISK": r"[1-9][0-9]{0,5}G",
        "MEM": r"[1-9][0-9]*[MG]",
        "SMP": r"[1-9][0-9]*",
        "ACCEL": r"auto|kvm|tcg",
        "RUNNER": r"direct|xtask",
        "API": r"true|false",
    }
    for key, pattern in patterns.items():
        if not re.fullmatch(pattern, values[key]):
            raise ValueError(f"Invalid DEV_{key}")
    directory = (root / values["DIR"] / values["NAME"]).resolve()
    if "," in str(directory):
        raise ValueError("QEMU disk paths cannot contain commas")
    return Dev(
        directory,
        values["NAME"],
        int(values["DISK"][:-1]) << 30,
        values["MEM"],
        int(values["SMP"]),
        values["ACCEL"],
        values["API"] == "true",
        values["RUNNER"],
    )
