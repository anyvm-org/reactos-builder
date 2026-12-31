"""hooks/host_beforeBuild.sh: how it gets the busybox-w32 sources and builds
them. The part of the hook up to the bootcd download runs in bash with a small
archive in place of busybox; sudo, curl and the mingw compiler are stubs."""
import gzip
import hashlib
import io
import re
import subprocess
import tarfile
import tempfile
import unittest
from pathlib import Path

HOOK = Path(__file__).resolve().parents[1] / "hooks" / "host_beforeBuild.sh"
PART = HOOK.read_text().split(
    'echo "=== reactos beforeBuild: fetching upstream bootcd')[0]
PIN = re.search(r'BUSYBOX_SRC_TAR_SHA256="(\w{64})"', PART).group(1)
VER = re.search(r'BUSYBOX_VER="(\S+)"', PART).group(1)

STUBS = r'''
sudo() { echo "$@" >> packages; }
i686-w64-mingw32-gcc() { : > "$WORK/anyvmtd.exe"; }
curl() { echo "${!#}" >> downloads; while [ "$1" != -o ]; do shift; done; cp response "$2"; }
'''
MAKEFILE = '''all: busybox.exe
busybox.exe: Makefile
\t@test -f .config
\t@cp .frp_describe busybox.exe
mingw32_defconfig:
\t@touch .config
'''


def archive(makefile):
    raw = io.BytesIO()
    with tarfile.open(fileobj=raw, mode="w") as tar:
        member = tarfile.TarInfo("busybox-w32-%s/Makefile" % VER)
        member.size = len(makefile)
        tar.addfile(member, io.BytesIO(makefile.encode()))
    return raw.getvalue()


class BusyboxBuild(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)
        self.work = self.dir / "build"
        self.work.mkdir()
        (self.dir / "files").mkdir()
        (self.dir / "files" / "anyvminst.cmd").write_text("exit\n")
        self.exe = self.work / "busybox.exe"
        self.cache = self.work / ("busybox-w32-%s.tar.gz" % VER)

    def run_hook(self, makefile=MAKEFILE, response=None, stubs=""):
        raw = archive(makefile)
        (self.dir / "response").write_bytes(
            gzip.compress(raw) if response is None else response)
        script = STUBS + stubs + PART.replace(
            PIN, hashlib.sha256(raw).hexdigest())
        return subprocess.run(
            ["bash", "-c", script], cwd=str(self.dir),
            env={"PATH": "/usr/bin:/bin", "VM_RELEASE": "0", "VM_OS_NAME": "reactos"},
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True)

    def downloads(self):
        log = self.dir / "downloads"
        return log.read_text().split() if log.exists() else []

    def assert_stopped(self, run):
        self.assertNotEqual(run.returncode, 0)
        self.assertFalse(self.exe.exists())

    def test_downloads_once_and_builds_every_time(self):
        for _ in range(2):
            run = self.run_hook()
            self.assertEqual(run.returncode, 0, run.stderr)
            self.assertEqual(self.exe.read_text(), VER + "\n")
            self.exe.unlink()
        self.assertEqual(self.downloads(), [
            "https://github.com/rmyorston/busybox-w32/archive/refs/tags/%s.tar.gz" % VER])
        packages = (self.dir / "packages").read_text().split()
        for name in ("gcc-mingw-w64-i686", "gcc", "libc6-dev", "make", "bzip2"):
            self.assertIn(name, packages)

    def test_a_damaged_cached_archive_is_downloaded_again(self):
        self.cache.write_bytes(gzip.compress(archive(MAKEFILE))[:-4])
        run = self.run_hook()
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(len(self.downloads()), 1)
        self.assertTrue(self.exe.exists())

    def test_other_sources_are_refused(self):
        self.assert_stopped(self.run_hook(
            response=gzip.compress(archive(MAKEFILE + "\n"))))
        self.assertFalse(self.cache.exists())
        self.assertFalse([d for d in self.work.iterdir() if d.is_dir()])

    def test_a_failed_download_stops_the_build(self):
        self.assert_stopped(self.run_hook(
            stubs='curl() { cp response "$7"; return 22; }\n'))
        self.assertFalse(self.cache.exists())

    def test_a_failed_configuration_or_compilation_stops_the_build(self):
        self.assert_stopped(self.run_hook(
            makefile=MAKEFILE.replace("touch .config", "touch .config; false")))
        run = self.run_hook(makefile=MAKEFILE.replace(
            "describe busybox.exe",
            "describe busybox.exe; echo no such type; false"))
        self.assert_stopped(run)
        self.assertIn("no such type", run.stderr)
        self.assertIn("FATAL: the busybox-w32 build failed", run.stderr)

    def test_an_unknown_cpu_count_stops_the_build(self):
        self.assert_stopped(self.run_hook(stubs="nproc() { return 1; }\n"))

    def test_nothing_left_by_an_earlier_build_is_used(self):
        self.assertEqual(self.run_hook().returncode, 0)
        self.exe.write_text("old")
        for tree in [d for d in self.work.iterdir() if d.is_dir()]:
            (tree / "busybox.exe").write_text("old")
            (tree / "Makefile").write_text("all mingw32_defconfig: ;\n")
        run = self.run_hook()
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(self.exe.read_text(), VER + "\n")


if __name__ == "__main__":
    unittest.main()
