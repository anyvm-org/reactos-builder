"""hooks/host_enablessh.py: the checks in the guest that let an image pass."""
import re
import sys
import unittest
from pathlib import Path

HOOK = Path(__file__).resolve().parents[1] / "hooks" / "host_enablessh.py"
RUNNING = "\tSTATE              : 4  RUNNING\n"
GOOD = RUNNING + "workdir-ok\npayload-ok\nanyvminst.cmd\ntar-ok\n"


class EnableSshHook(unittest.TestCase):
    def run_hook(self, text, alive=True):
        sent = []

        def telnet_exec(commands, settle):
            sent.extend(commands)
            return alive, text

        exec(compile(HOOK.read_text(), str(HOOK), "exec"), {
            "log": lambda line: None, "re": re, "sys": sys,
            "telnet_exec": telnet_exec})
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

    def test_a_daemon_that_is_not_the_service_stops_the_build(self):
        log = "anyvmtd not started by the SCM (1063); running standalone\n"
        for state in ("\tSTATE              : 1  STOPPED\n", ""):
            with self.subTest(state), self.assertRaises(SystemExit) as stop:
                self.run_hook(GOOD.replace(RUNNING, state) + log)
            self.assertEqual(stop.exception.code, 1)

    def test_a_dropped_session_stops_the_build(self):
        with self.assertRaises(SystemExit):
            self.run_hook(GOOD, alive=False)


if __name__ == "__main__":
    unittest.main()
