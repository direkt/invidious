import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class ToolingTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.work = Path(temp.name)

    def git(self, *args):
        return subprocess.check_output(["git", *args], cwd=self.work, text=True)

    def test_hook_preserves_unstaged_changes_and_formats_complete_files(self):
        self.git("init", "-q")
        partial = self.work / "partial.cr"
        partial.write_text("x = 1\n")
        self.git("add", ".")
        partial.write_text("x = 1\nz=3\n")
        hook = ["bash", ROOT / "scripts/git/pre-commit"]
        subprocess.run(hook, cwd=self.work, check=True)
        self.assertEqual(self.git("show", ":partial.cr"), "x = 1\n")
        self.assertEqual(partial.read_text(), "x = 1\nz=3\n")

        complete = self.work / "-both [words].cr"
        complete.write_text("y=2\n")
        self.git("--literal-pathspecs", "add", "--", complete.name)
        subprocess.run(hook, cwd=self.work, check=True)
        self.assertEqual(self.git("show", ":" + complete.name), "y = 2\n")
        self.assertEqual(complete.read_text(), "y = 2\n")

        partial.write_text("x=4\n")
        self.git("add", "partial.cr")
        partial.write_text("x = 4\n")
        self.assertNotEqual(subprocess.run(hook, cwd=self.work).returncode, 0)
        self.assertEqual(self.git("show", ":partial.cr"), "x=4\n")

    def test_rpm_installer(self):
        script = (ROOT / "scripts/install-dependencies.sh").read_text()
        # Feed synthetic os-release data and capture privileged commands locally.
        script = script.replace("/etc/os-release", "./os-release")
        sudo = self.work / "sudo"
        sudo.write_text('#!/bin/sh\ncase "$1" in tee) cat > repo ;; *) echo "$@" ;; esac\n')
        sudo.chmod(0o755)
        (self.work / "dnf").symlink_to("/bin/true")
        for distro, version, label, expected in [
            ("fedora", "43", "43 (Workstation Edition)", "Fedora_43"),
            ("fedora", "44", "44 (Prerelease)", "Fedora_Rawhide"),
            ("centos", "8", "8", "CentOS_8"),
            ("rhel", "7.9", "7.9", "RHEL_7"),
        ]:
            with self.subTest(distro=distro, version=version):
                (self.work / "os-release").write_text(
                    f'ID={distro}\nVERSION_ID={version}\nVERSION="{label}"\n'
                )
                output = subprocess.check_output(
                    ["sh"], cwd=self.work, input=script, text=True,
                    env={"PATH": f"{self.work}:{os.defpath}"},
                )
                self.assertIn("dnf -y install", output)
                self.assertIn("crystal postgresql", output)
                repo = (self.work / "repo").read_text().splitlines()
                url = f"https://download.opensuse.org/repositories/devel:/languages:/crystal/{expected}/"
                self.assertIn("baseurl=" + url, repo)
                self.assertIn("gpgkey=" + url + "repodata/repomd.xml.key", repo)

    def test_docker_spec_inputs(self):
        docker = (ROOT / "docker/Dockerfile").read_text()
        builder = docker.split(" AS builder\n")[1].split("\nFROM ")[0]
        setup, command, _ = builder.partition("crystal spec")
        self.assertTrue(command)
        install = next(line for line in setup.splitlines() if "shards install" in line)
        self.assertNotIn("--production", install)
        self.assertNotIn("--without-development", install)
        for path in ["spec/", "mocks/", "locales/", "config/config.example.yml"]:
            self.assertIn(f"COPY ./{path} ./{path}", setup)

    def test_docker_workflows_checkout_mock_fixtures(self):
        for name in ["ci", "build-nightly-container", "build-stable-container"]:
            workflow = (ROOT / f".github/workflows/{name}.yml").read_text()
            docker = workflow.split("uses: docker/setup-buildx")[0]
            checkout = docker.rsplit("uses: actions/checkout", 1)[-1]
            self.assertIn("submodules: true", checkout, name)
