"""Electron shell (desktop/main.js): syntax check plus behaviour against stubbed electron modules."""
import json
import os
import shutil
import subprocess
import unittest

import _support as S

NODE = shutil.which("node")
MAIN = S.REPO / "desktop" / "main.js"
HARNESS = S.REPO / "tests" / "desktop_harness.js"


@unittest.skipUnless(NODE, "node is not installed (Electron shell tests skipped)")
class DesktopShell(unittest.TestCase):
    def run_scenario(self, name, **env):
        out = subprocess.run([NODE, str(HARNESS), name], capture_output=True, text=True, timeout=60,
                             env={**os.environ, **env})
        self.assertEqual(out.returncode, 0, out.stderr)
        return json.loads(out.stdout.strip().splitlines()[-1])

    def test_syntax(self):
        for name in ("main.js", "preload.js"):
            result = subprocess.run([NODE, "--check", str(S.REPO / "desktop" / name)], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_web_studio_page_script_parses(self):
        import re
        import studio_web
        scripts = re.findall(r"<script>(.*?)</script>", studio_web.PAGE, re.S)
        self.assertTrue(scripts)
        path = S.tmpdir() / "page.js"
        path.write_text("\n".join(scripts), encoding="utf-8")
        result = subprocess.run([NODE, "--check", str(path)], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_port_must_be_a_valid_unprivileged_integer(self):
        for bad in ("80", "abc", "70000", "8765.5", "1e3"):
            got = self.run_scenario("start", STUDIOREC_PORT=bad)
            self.assertEqual(got.get("threw"), "RangeError", bad)

    def test_starts_the_bundled_backend_and_stops_it_with_sigterm(self):
        got = self.run_scenario("start", STUDIOREC_PORT="8765")
        (cmd, args), = got["spawned"]
        self.assertTrue(args[0].endswith(os.path.join("engine", "studio_web.py")), args)
        self.assertEqual(args[1:], ["--port", "8765"])
        self.assertEqual(got["killed"], ["SIGTERM"])
        self.assertEqual(got["loaded"] and got["loaded"][0], "http://127.0.0.1:8765")

    def test_only_the_studio_page_gets_camera_screen_and_mic(self):
        got = self.run_scenario("start", STUDIOREC_PORT="8765")
        p = got["permissions"]
        self.assertTrue(p["http://127.0.0.1:8765 media"])
        self.assertTrue(p["http://127.0.0.1:8765 display-capture"])
        self.assertFalse(p["http://127.0.0.1:8765 geolocation"])
        self.assertFalse(p["https://evil.example media"])
        self.assertFalse(p["http://127.0.0.1:9999 media"])
        self.assertFalse(got["permissionCheck"])
        shared = got["displayMedia"]
        self.assertEqual(shared["https://evil.example"], [])
        self.assertIn("video", shared["http://127.0.0.1:8765"])

    def test_a_second_instance_quits_without_starting_another_backend(self):
        got = self.run_scenario("second-instance", STUDIOREC_PORT="8765")
        self.assertTrue(got["quit"])
        self.assertEqual(got["spawned"], [])


if __name__ == "__main__":
    unittest.main()
