from functools import partial
import hashlib
from http.server import SimpleHTTPRequestHandler, HTTPServer
import io
import os
from pathlib import Path
import subprocess
import tarfile
import tempfile
from threading import Thread
import unittest

ROOT = Path(__file__).resolve().parents[2]


class PlayerDependenciesTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        temp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(temp.cleanup)
        cls.registry = Path(temp.name)
        handler = partial(SimpleHTTPRequestHandler, directory=temp.name)
        server = HTTPServer(("127.0.0.1", 0), handler)
        cls.addClassCleanup(server.server_close)
        Thread(target=server.serve_forever, daemon=True).start()
        cls.addClassCleanup(server.shutdown)
        # Compile the installer once, routing only the npm host to the local fixture.
        script = (ROOT / "scripts/fetch-player-dependencies.cr").read_text()
        source = cls.registry / "fetch.cr"
        source.write_text(script.replace("https://registry.npmjs.org", f"http://127.0.0.1:{server.server_port}"))
        cls.install = cls.registry / "fetch"
        subprocess.run(["crystal", "build", source, "-o", cls.install], check=True)

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.work = Path(temp.name)
        self.dest = self.work / "assets/videojs/video.js"
        self.dest.mkdir(parents=True)
        self.marker = self.dest / "versions.yml"

    def fetch(self, valid=True):
        package = self.registry / "video.js/-/video.js-1.0.0.tgz"
        package.parent.mkdir(parents=True, exist_ok=True)
        with tarfile.open(package, "w:gz") as archive:
            member = tarfile.TarInfo("package/dist/video.js" if valid else "package/dist/wrong.js")
            member.size = 2
            archive.addfile(member, io.BytesIO(b"js"))
        digest = hashlib.sha1(package.read_bytes()).hexdigest()
        (self.work / "videojs-dependencies.yml").write_text(f"video.js:\n  version: 1.0.0\n  shasum: {digest}\n")
        return subprocess.run([self.install], cwd=self.work, env={**os.environ, "TMPDIR": str(self.work)})

    def test_interrupted_install_without_marker(self):
        self.assertEqual(self.fetch().returncode, 0)
        self.assertTrue(self.marker.is_file())
        self.assertEqual((self.dest / "video.js").read_bytes(), b"js")

    def test_matching_version_with_missing_script(self):
        self.marker.write_text("version: 1.0.0\nminified: false\n")
        self.assertEqual(self.fetch().returncode, 0)
        self.assertEqual((self.dest / "video.js").read_bytes(), b"js")

    def test_bad_layout_cannot_claim_success_and_can_be_retried(self):
        self.dest.rmdir()
        self.assertNotEqual(self.fetch(valid=False).returncode, 0)
        self.assertFalse(self.marker.exists())
        self.assertFalse(list(self.work.glob("*invidious-videojs*")))
        self.assertEqual(self.fetch().returncode, 0)
        self.assertEqual((self.dest / "video.js").read_bytes(), b"js")

    def test_matching_install_skips_download(self):
        self.marker.write_text("version: 1.0.0\nminified: false\n")
        script = self.dest / "video.js"
        script.write_bytes(b"existing")
        self.assertEqual(self.fetch(valid=False).returncode, 0)
        self.assertEqual(script.read_bytes(), b"existing")
