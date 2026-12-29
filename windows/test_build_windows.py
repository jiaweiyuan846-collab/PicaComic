import os
from pathlib import Path
import runpy
import subprocess
import tempfile
import unittest
from unittest.mock import patch


SCRIPT = Path(__file__).with_name("build_windows.py").resolve()


class PackageTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.addCleanup(os.chdir, Path.cwd())
        os.chdir(temp.name)
        Path("windows").mkdir()
        self.originals = {
            Path("pubspec.yaml"): b"version: 1.0.0+2\nflutter:\n",
            Path("windows/build.iss"): b"{{version}}\n{{root_path}}\n",
        }
        for template, content in self.originals.items():
            template.write_bytes(content)

    def check_restored(self):
        for template, content in self.originals.items():
            self.assertTrue(template.read_bytes() == content, template.name)

    def test_failed_commands_stop_packaging(self):
        for failing in ("flutter", "tar", "iscc"):
            with self.subTest(command=failing):
                calls = []

                def run(args, **kwargs):
                    calls.append(args[0])
                    result = subprocess.CompletedProcess(args, int(args[0] == failing))
                    if kwargs.get("check"):
                        result.check_returncode()
                    return result

                with patch("subprocess.run", run):
                    with self.assertRaises(subprocess.CalledProcessError):
                        runpy.run_path(str(SCRIPT), run_name="__main__")
                self.assertEqual(calls[-1], failing)
                self.check_restored()

    def test_interrupted_commands_restore_templates(self):
        for failing in ("flutter", "iscc"):
            with self.subTest(command=failing):
                def run(args, **kwargs):
                    if args[0] == failing:
                        raise KeyboardInterrupt

                with patch("subprocess.run", run):
                    with self.assertRaises(KeyboardInterrupt):
                        runpy.run_path(str(SCRIPT), run_name="__main__")
                self.check_restored()
