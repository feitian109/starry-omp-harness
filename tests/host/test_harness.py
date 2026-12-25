"""Host contracts that do not require a VM or toolchain."""

import os
import shutil
import tempfile
import tomllib
import unittest
from pathlib import Path
from unittest.mock import patch

from harness import config, image, omp, qemu


class HarnessTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.enterContext(patch.dict(os.environ, {}, clear=True))

    def test_existing_environment_and_override_order(self):
        shutil.copy(config.ROOT / ".dev.toml.example", self.root)
        (self.root / ".dev.toml").write_text(
            '[vm]\nname = "rust"\ncpus = 6\nmemory = "4G"\naccel = "tcg"\nrunner = "xtask"\n'
            "[omp]\ninject_api = false\n"
        )
        os.environ.update(NAME="ambient", DEV_MEM="6G", DEV_DISK="16G", DEV_RUNNER="direct")
        dev = config.development({"DISK": "24G"}, self.root)
        self.assertEqual(dev.directory, self.root / ".dev/rust")
        self.assertFalse(dev.api)
        self.assertEqual(dev.size, 24 << 30)
        self.assertEqual(dev.runner, "direct")
        dev_xtask = config.development({"DISK": "24G", "RUNNER": "xtask"}, self.root)
        self.assertEqual(dev_xtask.runner, "xtask")
        args = tomllib.loads(qemu.configured(dev))["args"]
        self.assertEqual(args[args.index("-m") + 1], "6G")
        self.assertEqual(args[args.index("-smp") + 1], "6")
        with self.assertRaises(ValueError):
            config.development({"NAME": "../other"}, self.root)
        with self.assertRaises(ValueError):
            config.development({"RUNNER": "invalid"}, self.root)
        with self.assertRaises(ValueError):
            config.runner_mode("invalid")

    def test_interactive_configs_clear_fail_regex_while_templates_keep_it(self):
        for accel in ("kvm", "tcg"):
            with qemu.template(accel).open("rb") as stream:
                self.assertTrue(tomllib.load(stream)["fail_regex"])
            self.assertEqual(tomllib.loads(qemu.interactive(accel))["fail_regex"], [])
        dev = config.Dev(self.root, "example", 1 << 30, "3G", 4, "tcg", False, "xtask")
        rendered = tomllib.loads(qemu.configured(dev))
        self.assertEqual(rendered["fail_regex"], [])
        self.assertEqual(rendered["args"][rendered["args"].index("-m") + 1], "3G")
        self.assertEqual(rendered["args"][rendered["args"].index("-smp") + 1], "4")

    def test_direct_command_wires_rootfs_policy_and_uefi(self):
        image_path = self.root / "rootfs.img"
        ovmf_code = self.root / "code.fd"
        vars_fd = self.root / "vars.fd"
        esp_dir = self.root / "esp"

        disposable_cmd = qemu.direct_command(
            "tcg", image_path, ovmf_code, vars_fd, esp_dir, persist=False
        )
        self.assertEqual(disposable_cmd[0], "qemu-system-x86_64")
        self.assertIn(
            f"id=disk0,if=none,format=raw,file={image_path},snapshot=on",
            disposable_cmd,
        )
        self.assertIn(f"if=pflash,format=raw,unit=0,readonly=on,file={ovmf_code}", disposable_cmd)
        self.assertIn(f"if=pflash,format=raw,unit=1,file={vars_fd}", disposable_cmd)
        self.assertIn(f"format=raw,file=fat:rw:{esp_dir}", disposable_cmd)

        persist_cmd = qemu.direct_command(
            "tcg",
            image_path,
            ovmf_code,
            vars_fd,
            esp_dir,
            memory="3G",
            cpus=4,
            persist=True,
        )
        self.assertEqual(persist_cmd[persist_cmd.index("-m") + 1], "3G")
        self.assertEqual(persist_cmd[persist_cmd.index("-smp") + 1], "4")
        self.assertIn(f"id=disk0,if=none,format=raw,file={image_path}", persist_cmd)
        self.assertFalse(any("snapshot=on" in arg for arg in persist_cmd))

    def test_failed_resize_preserves_original(self):
        lock = self.root / "vm.lock"
        with image.locked(lock), self.assertRaisesRegex(ValueError, "busy"), image.locked(lock):
            self.fail("concurrent access")
        with image.locked(lock):
            disk = self.root / "rootfs.img"
            disk.write_bytes(b"original")
            dev = config.Dev(self.root, "example", 1 << 30, "4G", 2, "auto", False)

            def interrupted(path, size):
                self.assertEqual(path.read_bytes(), b"original")
                path.write_bytes(b"partial")
                raise OSError("resize failed")

            with (
                patch("harness.image.sp.run") as check,
                patch("harness.image.copy_disk", shutil.copyfile),
                patch("harness.image.grow", interrupted),
                self.assertRaisesRegex(OSError, "resize failed"),
            ):
                check.return_value.returncode = 0
                image.development_disk(dev, "resize")
            self.assertEqual(disk.read_bytes(), b"original")
            self.assertFalse(list(self.root.glob(".work.*")))

    def test_provider_is_data_not_a_command(self):
        env = self.root / ".env"
        settings = "OMP_API=openai-responses\nOMP_BASE_URL=https://example.org\nOMP_MODEL=test\n"
        env.write_text(settings + "OMP_API_KEY=a'b\n")
        self.assertIn(b"apiKey: 'a''b'", omp.provider(env)["models.yml"])
        env.write_text(settings + "OMP_API_KEY=!command\n")
        with self.assertRaises(ValueError):
            omp.provider(env)
