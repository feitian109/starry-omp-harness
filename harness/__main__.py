"""Command-line entry point for the host harness."""

import argparse
import os
import subprocess
import sys

from . import config, image, qemu, testing


def parser() -> argparse.ArgumentParser:
    cli = argparse.ArgumentParser(prog="python3 -m harness")
    commands = cli.add_subparsers(dest="command", required=True)
    commands.add_parser("prepare", help="Prepare a private StarryOS image")
    run = commands.add_parser("run", help="Start a disposable StarryOS shell")
    run.add_argument(
        "--runner",
        choices=("direct", "xtask"),
        default=None,
        help="QEMU launch mode: direct (default) or xtask",
    )
    dev = commands.add_parser("dev", help="Manage persistent environments")
    dev.add_argument(
        "action", nargs="?", choices=("run", "prepare", "info", "resize"), default="run"
    )
    for key in config.FIELDS.values():
        dev.add_argument("--" + key.lower(), dest=key, default=argparse.SUPPRESS)
    commands.add_parser("test-host", help="Run Linux host probes without QEMU")
    test = commands.add_parser("test", help="Run StarryOS guest suites in QEMU")
    test.add_argument("--suite", default="all")
    test.add_argument("--timeout", type=float, default=300)
    test.add_argument("--boot-timeout", type=float, default=120)
    test.add_argument("--with-api", action="store_true")
    test.add_argument("--quiet", action="store_true")
    test.set_defaults(accel="auto")
    for accel in ("kvm", "tcg"):
        test.add_argument("--" + accel, dest="accel", action="store_const", const=accel)
    return cli


def main() -> int:
    os.umask(0o077)
    os.chdir(config.ROOT)
    args = parser().parse_args()
    if args.command == "prepare":
        print(image.prepare())
    elif args.command == "run":
        qemu.run(config.runner_mode(args.runner))
    elif args.command == "dev":
        overrides = {key: vars(args)[key] for key in config.FIELDS.values() if key in vars(args)}
        if args.action == "resize" and "DISK" not in overrides:
            raise ValueError("Specify DISK explicitly, e.g. --disk 128G")
        qemu.develop(config.development(overrides), args.action)
    else:
        return testing.run(args)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f"harness: {error}")
