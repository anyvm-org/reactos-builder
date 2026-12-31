"""hooks/host_enablessh.py: the checks in the guest that let an image pass."""
import sys
import unittest
from pathlib import Path

HOOK = Path(__file__).resolve().parents[1] / "hooks" / "host_enablessh.py"
GOOD = "STATE : 4  RUNNING\nworkdir-ok\npayload-ok\nanyvminst.cmd\ntar-ok\n"


class EnableSshHook(unittest.TestCase):
    def run_hook(self, text, alive=True):
        sent = []

        def telnet_exec(commands, settle):
            sent.extend(commands)
            return alive, text

        exec(compile(HOOK.read_text(), str(HOOK), "exec"), {
            "log": lambda line: None, "sys": sys, "telnet_exec": telnet_exec})
        return sent

    def test_a_working_guest_passes_and_its_tar_was_run(self):
        sent = self.run_hook(GOOD)
        self.assertIn(
            "C:\\anyvm\\tar.exe -cf - -C C:/anyvm anyvminst.cmd | "
            "C:\\anyvm\\tar.exe -tf - anyvminst.cmd && echo tar^-ok", sent)
        for marker in ("workdir-ok", "payload-ok", "tar-ok"):
            self.assertNotIn(marker, "\n".join(sent))

    def test_every_missing_piece_stops_the_build(self):
        for piece in ("RUNNING", "workdir-ok", "payload-ok", "tar-ok"):
            with self.subTest(piece), self.assertRaises(SystemExit) as stop:
                self.run_hook(GOOD.replace(piece, ""))
            self.assertEqual(stop.exception.code, 1)

    def test_a_dropped_session_stops_the_build(self):
        with self.assertRaises(SystemExit):
            self.run_hook(GOOD, alive=False)


if __name__ == "__main__":
    unittest.main()
