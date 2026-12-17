"""Verify the pinned OMP binary and render guest configuration."""

import hashlib
import re
import subprocess
import tempfile
from pathlib import Path

from .config import CACHE, ENV, assignments

VERSION = "v19.5.1"
SHA = "eedf4e827fe7baaecb1e7f06445b6ed2a02f0269fdbbd04d721542dd528443e1"
URL = f"https://github.com/can1357/oh-my-pi/releases/download/{VERSION}/omp-linux-musl-x64"


def verified(path: Path) -> bool:
    if not path.is_file():
        return False
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest() == SHA


def binary() -> Path:
    cached = CACHE / f"omp-{VERSION}"
    if not verified(cached):
        with tempfile.TemporaryDirectory(dir=CACHE) as tmp:
            download = Path(tmp) / "omp"
            subprocess.run(["curl", "-fsSL", "--retry", "3", "-o", download, URL], check=True)
            if not verified(download):
                raise ValueError("OMP download failed SHA-256 verification")
            download.chmod(0o755)
            download.replace(cached)
    return cached


def provider(path: Path = ENV) -> dict[str, bytes]:
    fields = assignments(path, {"OMP_API", "OMP_BASE_URL", "OMP_MODEL", "OMP_API_KEY"})
    api = fields.get("OMP_API")
    if api not in {"openai-completions", "openai-responses", "anthropic-messages"}:
        raise ValueError("Invalid .env: unsupported OMP_API")
    url = fields.get("OMP_BASE_URL", "")
    model = fields.get("OMP_MODEL", "")
    key = fields.get("OMP_API_KEY", "")
    if not re.fullmatch(r"https://[a-zA-Z0-9._-]+(:[0-9]+)?(/\S*)?", url):
        raise ValueError("Invalid .env: expected HTTPS API root")
    if key.startswith("!") or not all(
        s and s.isprintable() and not any(c.isspace() for c in s) for s in (key, model, url)
    ):
        raise ValueError("Invalid .env: missing or invalid provider settings")
    url, model, key = (s.replace("'", "''") for s in (url, model, key))
    models = f"""providers:
  starry:
    baseUrl: '{url}'
    api: {api}
    apiKey: '{key}'
    models:
      - id: '{model}'
        name: '{model}'
"""
    config = f"""startup:
  setupWizard: false
modelRoles:
  default: 'starry/{model}'
"""
    return {"models.yml": models.encode(), "config.yml": config.encode()}
