"""Security and behaviour tests for engine/studio_web.py (stdlib server, started on a random loopback port)."""
import http.client
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import textwrap
import threading
import time
import unittest
from pathlib import Path

import _support as S

import studio_web as W

SECRET = "TOP-SECRET-CONTENT"


class WebCase(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.base = S.tmpdir("studiorec-web-")
        cls.root = cls.base / "sessions"
        cls.root.mkdir()
        cls._install = W.INSTALL_DIR
        W.INSTALL_DIR = cls.base / "no-install"      # engine_python -> this interpreter
        (cls.base / "secret.json").write_text(SECRET)
        (cls.base / "secret.mp4").write_text(SECRET)
        (cls.base / "secret.txt").write_text(SECRET)
        cls.server = W.StudioServer(0, cls.root)
        cls.port = cls.server.port
        cls.thread = threading.Thread(target=cls.server.serve_forever, daemon=True)
        cls.thread.start()
        s = cls.root / "s1"
        s.mkdir()
        (s / "final.mp4").write_bytes(b"0123456789" * 100)
        (s / "screen.mov").write_bytes(b"x" * 64)
        (s / "notes.txt").write_text("not served")
        (s / "edit.json").write_text(json.dumps({"layout": "side", "clips": []}))
        (s / "segments.json").write_text("[]")
        (s / "clips").mkdir()
        (s / "clips" / "social_1.mp4").write_bytes(b"clip")
        os.symlink(cls.base / "secret.mp4", s / "link.mp4")
        os.symlink(cls.base, s / "linkdir")
        os.symlink(cls.base, cls.root / "linksession")
        (cls.root / ".hidden").mkdir()
        (cls.root / ".hidden" / "final.mp4").write_text(SECRET)

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown_jobs()
        cls.server.shutdown()
        cls.server.server_close()
        W.INSTALL_DIR = cls._install
        shutil.rmtree(cls.base, ignore_errors=True)

    def request(self, method, path, body=None, headers=None, host=None):
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=30)
        hdrs = {"Host": host or f"127.0.0.1:{self.port}", **(headers or {})}
        if body is not None and not isinstance(body, (bytes, bytearray)):
            body = json.dumps(body).encode()
            hdrs.setdefault("Content-Type", "application/json")
        try:
            conn.request(method, path, body=body, headers=hdrs)
            resp = conn.getresponse()
            data = resp.read()
            return resp.status, dict(resp.getheaders()), data
        finally:
            conn.close()

    def post(self, path, body, **kw):
        return self.request("POST", path, body, **kw)

    def json(self, resp):
        return json.loads(resp[2].decode("utf-8"))


class Basics(WebCase):
    def test_health_page_and_security_headers(self):
        status, headers, body = self.request("GET", "/api/health")
        self.assertEqual((status, json.loads(body)["ok"]), (200, True))
        self.assertEqual(headers["X-Content-Type-Options"], "nosniff")
        status, headers, body = self.request("GET", "/")
        self.assertEqual(status, 200)
        self.assertIn("default-src 'none'", headers["Content-Security-Policy"])
        self.assertIn("frame-ancestors 'none'", headers["Content-Security-Policy"])
        self.assertEqual(self.request("HEAD", "/api/health")[2], b"")
        self.assertEqual(self.request("GET", "/nope")[0], 404)

    def test_server_only_listens_on_loopback_and_clients_time_out(self):
        self.assertEqual(self.server.server_address[0], "127.0.0.1")
        self.assertGreater(W.Handler.timeout, 0)

    def test_dns_rebinding_host_headers_are_rejected(self):
        for host in ("evil.example", "evil.example:%d" % self.port, "127.0.0.1.evil.example", "localhost.evil.com",
                     "127.0.0.1:1"):
            self.assertEqual(self.request("GET", "/api/health", host=host)[0], 403, host)
        self.assertEqual(self.request("GET", "/api/health", host=f"localhost:{self.port}")[0], 200)


class WriteProtection(WebCase):
    def edit(self, headers=None, body=None, ctype="application/json"):
        h = {"Content-Type": ctype, **(headers or {})}
        return self.post("/api/session/s1/edit", json.dumps(body or {"layout": "side"}).encode(), headers=h)

    def test_cross_origin_and_cross_site_writes_are_rejected(self):
        self.assertEqual(self.edit({"Origin": "https://evil.example"})[0], 403)
        self.assertEqual(self.edit({"Origin": "http://127.0.0.1:1"})[0], 403)
        self.assertEqual(self.edit({"Origin": "null"})[0], 403)
        self.assertEqual(self.edit({"Sec-Fetch-Site": "cross-site"})[0], 403)
        self.assertEqual(self.edit({"Sec-Fetch-Site": "same-site"})[0], 403)

    def test_simple_cors_content_types_are_rejected(self):
        for ctype in ("text/plain", "application/x-www-form-urlencoded", "text/html"):
            self.assertEqual(self.edit(ctype=ctype)[0], 415, ctype)

    def test_same_origin_write_works_and_unknown_keys_are_not_stored(self):
        origin = f"http://127.0.0.1:{self.port}"
        resp = self.edit({"Origin": origin}, {"layout": "present", "intro": "/etc/passwd", "logo": "/etc/passwd",
                                              "cam_x": 7})
        self.assertEqual(resp[0], 200, resp[2])
        edit = json.loads((self.root / "s1" / "edit.json").read_text())
        self.assertEqual((edit["layout"], edit["cam_x"]), ("present", 1.0))
        self.assertNotIn("/etc/passwd", json.dumps(edit))
        self.assertEqual(self.edit({"Origin": origin}, {"layout": "side"})[0], 200)

    def test_invalid_edit_payloads(self):
        for body in ({"layout": "evil"}, {"fps": 45}, {"captions": "yes"}, {"cuts": [1]}, {"cuts": "x"},
                     {"trim_end": "abc"}, {"cam_size": "x"}, {"ai_provider": "rm"}, {"cuts": [{}] * 5001},
                     {"cut_toggle": {"index": 99, "accepted": True}}):
            self.assertEqual(self.edit(body=body)[0], 400, body)
        raw = self.post("/api/session/s1/edit", b'{"trim_start": NaN}', headers={"Content-Type": "application/json"})
        self.assertEqual(raw[0], 400)
        raw = self.post("/api/session/s1/edit", b'{"cam_x": Infinity}', headers={"Content-Type": "application/json"})
        self.assertEqual(raw[0], 400)

    def test_body_size_and_shape_limits(self):
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)   # declare a huge body, send none
        conn.putrequest("POST", "/api/session/s1/edit", skip_host=True)
        conn.putheader("Host", f"127.0.0.1:{self.port}")
        conn.putheader("Content-Type", "application/json")
        conn.putheader("Content-Length", str(W.MAX_JSON_BYTES + 10))
        conn.endheaders()
        self.assertEqual(conn.getresponse().status, 413)
        conn.close()
        self.assertEqual(self.post("/api/session/s1/edit", b"[1]", headers={"Content-Type": "application/json"})[0], 400)
        self.assertEqual(self.post("/api/session/s1/edit", b"{bad", headers={"Content-Type": "application/json"})[0], 400)
        self.assertEqual(self.post("/api/session/s1/edit", b"", headers={"Content-Type": "application/json"})[0], 400)

    def test_upload_size_is_checked_before_reading_the_body(self):
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        conn.putrequest("POST", "/api/upload", skip_host=True)
        conn.putheader("Host", f"127.0.0.1:{self.port}")
        conn.putheader("Content-Type", "application/octet-stream")
        conn.putheader("Content-Length", str(W.MAX_UPLOAD_BYTES + 1))
        conn.endheaders()
        self.assertEqual(conn.getresponse().status, 413)
        conn.close()
        self.assertEqual(self.post("/api/upload", b"", headers={"Content-Type": "application/octet-stream"})[0], 413)

    def test_segments_validation(self):
        ok = self.post("/api/session/s1/segments", {"segments": [{"start": 0, "end": 1, "text": "שלום"}]})
        self.assertEqual(ok[0], 200)
        for bad in ([{"start": "x", "end": 1, "text": "a"}], [{"start": 2, "end": 1, "text": "a"}],
                    [{"start": -1, "end": 1, "text": "a"}], "nope"):
            self.assertEqual(self.post("/api/session/s1/segments", {"segments": bad})[0], 400, bad)
        self.assertEqual(self.post("/api/session/s1/segments", b'{"segments":[{"start":1e999,"end":1e999,"text":"a"}]}',
                                   headers={"Content-Type": "application/json"})[0], 400)


class MediaServing(WebCase):
    def test_valid_files_ranges_and_headers(self):
        status, headers, body = self.request("GET", "/media/s1/final.mp4")
        self.assertEqual((status, len(body), headers["Content-Type"]), (200, 1000, "video/mp4"))
        self.assertEqual(headers["X-Content-Type-Options"], "nosniff")
        status, headers, body = self.request("GET", "/media/s1/final.mp4", headers={"Range": "bytes=0-9"})
        self.assertEqual((status, body, headers["Content-Range"]), (206, b"0123456789", "bytes 0-9/1000"))
        self.assertEqual(self.request("GET", "/media/s1/final.mp4", headers={"Range": "bytes=-5"})[2], b"56789")
        self.assertEqual(self.request("GET", "/media/s1/final.mp4", headers={"Range": "bytes=995-"})[2], b"56789")
        self.assertEqual(self.request("HEAD", "/media/s1/final.mp4")[2], b"")
        self.assertEqual(self.request("GET", "/media/s1/clips/social_1.mp4")[2], b"clip")
        _, headers, _ = self.request("GET", "/media/s1/final.mp4?download=1")
        self.assertIn("attachment", headers["Content-Disposition"])

    def test_malformed_ranges_never_crash(self):
        for value in ("bytes=5-2", "bytes=abc", "bytes=0-1,5-6", "bytes=-", "bytes=99999999999999999999-", "items=0-1",
                      "bytes=1000-", "bytes=-0"):
            status = self.request("GET", "/media/s1/final.mp4", headers={"Range": value})[0]
            self.assertIn(status, (200, 206, 416), value)

    def test_path_traversal_symlinks_and_odd_encodings_never_leak(self):
        attempts = [
            "/media/s1/../secret.json", "/media/s1/%2e%2e/secret.json", "/media/s1/%2e%2e%2fsecret.json",
            "/media/s1/..%2fsecret.json", "/media/s1/%2E%2E/secret.mp4", "/media/s1/..%5csecret.mp4",
            "/media/s1/....//secret.mp4", "/media/s1/%2fetc%2fpasswd", "/media/s1//etc/passwd",
            "/media/s1/%00.mp4", "/media/s1/final.mp4%00.txt", "/media/s1/link.mp4", "/media/s1/linkdir/secret.mp4",
            "/media/s1/linkdir/secret.json", "/media/linksession/secret.mp4", "/media/linksession/secret.json",
            "/media/%2e%2e/secret.json", "/media/../secret.json", "/media/.hidden/final.mp4",
            "/media/.incoming/x.mp4", "/media/s1%2f..%2fs1/final.mp4", "/media/s1/clips/../../secret.mp4",
            "/media/s1/%252e%252e/secret.mp4", "/media/s1/notes.txt", "/media/s1/secret.txt", "/media/%00/x.mp4",
            "/media/s1/", "/media/s1", "/media/", "/media",
        ]
        for url in attempts:
            status, _, body = self.request("GET", url)
            self.assertIn(status, (400, 403, 404), url)
            self.assertNotIn(SECRET.encode(), body, url)

    def test_session_names_are_validated_on_every_endpoint(self):
        for name in ("..", ".hidden", "s1%2f..", "%2e%2e", "linksession", "a%00b", "s1%5c", "C%3A", ""):
            for url in (f"/api/session/{name}", f"/api/session?id={name}"):
                self.assertIn(self.request("GET", url)[0], (400, 404), url)
            self.assertIn(self.post(f"/api/session/{name}/edit", {"layout": "side"})[0], (400, 404), name)
            status = self.post("/api/run", {"cmd": "render", "session": name.replace("%2f", "/").replace("%2e", ".")})[0]
            self.assertIn(status, (400, 404), name)

    def test_listing_hides_dotfiles_and_symlinks(self):
        names = [s["name"] for s in self.json(self.request("GET", "/api/sessions"))["sessions"]]
        self.assertEqual(names, ["s1"])
        detail = self.json(self.request("GET", "/api/session/s1"))
        self.assertEqual(detail["files"]["clips"], ["clips/social_1.mp4"])
        self.assertNotIn("link.mp4", json.dumps(detail))


class RunEndpoint(WebCase):
    def capture_args(self, payload):
        captured = {}
        original = self.server.start_engine_job

        def fake(cmd, session, args):
            captured["args"] = args
            return W.Job(cmd, session, args)
        self.server.start_engine_job = fake
        try:
            resp = self.post("/api/run", payload)
        finally:
            self.server.start_engine_job = original
        return resp, captured.get("args")

    def test_validation(self):
        for payload in ({"cmd": "rm -rf /", "session": "s1"}, {"cmd": "render; id", "session": "s1"},
                        {"cmd": "render", "session": "s1", "provider": "bash"},
                        {"cmd": "render", "session": "s1", "lang": "../x"},
                        {"cmd": "render", "session": "s1", "layout": "x"},
                        {"cmd": "render_clips", "session": "s1", "clip_id": "../etc"},
                        {"cmd": "render_clips", "session": "s1", "clip_id": "a b"},
                        {"cmd": "render_clips", "session": "s1", "clip_id": ["x"]},
                        {"cmd": "render", "session": "nope"}, {"cmd": "", "session": "s1"}, {"session": "s1"}):
            self.assertIn(self.post("/api/run", payload)[0], (400, 404), payload)

    def test_untrusted_strings_reach_the_engine_as_single_argv_items(self):
        nasty = "--help; $(touch /tmp/pwned) `id` | cat && -x"
        resp, args = self.capture_args({"cmd": "ai_edit", "session": "s1", "instruction": nasty, "provider": "gemini",
                                        "auto": True})
        self.assertEqual(resp[0], 200, resp[2])
        self.assertIn("--instruction=" + nasty, args)          # one argv item, `=` form: never parsed as an option
        self.assertEqual(args.count("--instruction=" + nasty), 1)
        self.assertEqual(args[:2], [self.server.engine_python, str(self.server.engine)])

    def test_instruction_starting_with_a_dash_is_accepted_by_the_engine_parser(self):
        import argparse
        import studiorec_engine as e
        resp, args = self.capture_args({"cmd": "claude", "session": "s1", "instruction": "--remove the intro"})
        ap = argparse.ArgumentParser()
        ap.add_argument("cmd")
        ap.add_argument("session")
        ap.add_argument("--instruction", default="")
        ns, rest = ap.parse_known_args(args[2:])
        self.assertEqual(ns.instruction, "--remove the intro")


class JobLifecycle(WebCase):
    STUB = textwrap.dedent("""
        import subprocess, sys, time
        child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)"])
        print("child", child.pid, flush=True)
        time.sleep(60)
    """)

    def start_stub(self, session="s1"):
        stub = self.base / "stub_engine.py"
        stub.write_text(self.STUB)
        old = self.server.engine
        self.server.engine = stub
        try:
            resp = self.post("/api/run", {"cmd": "autocut", "session": session})
        finally:
            self.server.engine = old
        self.assertEqual(resp[0], 200, resp[2])
        return self.json(resp)["id"]

    def wait_for(self, predicate, timeout=15):
        end = time.time() + timeout
        while time.time() < end:
            value = predicate()
            if value:
                return value
            time.sleep(0.1)
        return None

    @S.POSIX
    def test_cancel_stops_the_whole_process_tree_and_busy_session_rejects_edits(self):
        jid = self.start_stub()
        snap = self.wait_for(lambda: next((l for l in self.json(self.request("GET", f"/api/job/{jid}"))["log"]
                                            if l.startswith("child ")), None))
        self.assertTrue(snap, "stub never reported its child")
        pid = int(snap.split()[1])
        self.assertEqual(self.post("/api/run", {"cmd": "autocut", "session": "s1"})[0], 409)       # one job per session
        self.assertEqual(self.post("/api/session/s1/edit", {"layout": "side"})[0], 409)
        self.assertEqual(self.post("/api/session/s1/segments", {"segments": []})[0], 409)
        self.assertEqual(self.post("/api/job/nope/cancel", {})[0], 404)
        self.assertEqual(self.json(self.post(f"/api/job/{jid}/cancel", {}))["cancelled"], True)
        done = self.wait_for(lambda: not self.json(self.request("GET", f"/api/job/{jid}"))["running"])
        self.assertTrue(done, "job still running after cancel")
        job = self.json(self.request("GET", f"/api/job/{jid}"))
        self.assertEqual((job["ok"], job["error"]), (False, "Cancelled"))
        def alive():
            try:
                os.kill(pid, 0)
                # a zombie child of this test process still answers kill(0); check the state
                state = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True).stdout
                return bool(state.strip()) and not state.strip().startswith("Z")
            except OSError:
                return False
        self.assertTrue(self.wait_for(lambda: not alive(), 10), "child process survived the cancel")
        self.assertEqual(self.post("/api/session/s1/edit", {"layout": "side"})[0], 200)  # idle again

    @S.POSIX
    def test_server_shutdown_cancels_running_jobs(self):
        jid = self.start_stub()
        self.assertTrue(self.wait_for(lambda: self.server.jobs[jid].proc is not None))
        pid = self.server.jobs[jid].proc.pid
        self.server.shutdown_jobs()
        self.assertFalse(self.server.jobs[jid].running)
        self.assertTrue(self.wait_for(lambda: subprocess.run(["ps", "-p", str(pid)], capture_output=True).returncode != 0, 10))

    def test_a_real_engine_job_runs_to_completion_with_log_streaming(self):
        s = self.root / "real"
        s.mkdir()
        (s / "mic.wav").write_bytes(b"x")
        (s / "edit.json").write_text("{}")
        (s / "segments.json").write_text(json.dumps([{"start": 0, "end": 1, "text": "קלוד מחק"}, {"start": 1, "end": 2, "text": "x"}]))
        (s / "screen.mov").write_bytes(b"x")
        resp = self.post("/api/run", {"cmd": "autocut", "session": "real"})
        self.assertEqual(resp[0], 200, resp[2])
        jid = self.json(resp)["id"]
        self.assertTrue(self.wait_for(lambda: not self.json(self.request("GET", f"/api/job/{jid}"))["running"]))
        job = self.json(self.request("GET", f"/api/job/{jid}"))
        self.assertTrue(job["ok"], job)
        self.assertTrue(any("פקודות" in line for line in job["log"]))
        self.assertEqual(len(job["lines"]), job["next"])
        self.assertEqual(self.json(self.request("GET", f"/api/job/{jid}?since={job['next']}"))["lines"], [])
        cuts = json.loads((s / "edit.json").read_text())["cuts"]
        self.assertEqual([(c["start"], c["end"], c["source"]) for c in cuts], [(0.0, 1.0, "voice")])


@S.NEEDS_FFMPEG
class Upload(WebCase):
    @classmethod
    def setUpClass(cls):
        super().setUpClass()
        cls.clip = cls.base / "clip.mp4"
        S.ffmpeg("-f", "lavfi", "-i", "testsrc2=s=321x181:r=30:d=2", "-f", "lavfi", "-i", "sine=f=440:r=48000:d=2",
                 "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac", cls.clip)

    def incoming(self):
        return [p.name for p in (self.root / ".incoming").iterdir()]

    def multipart(self, parts):
        boundary = "----studiorec-test-boundary"
        body = b""
        for name, filename, content in parts:
            disposition = f'form-data; name="{name}"' + (f'; filename="{filename}"' if filename is not None else "")
            body += f"--{boundary}\r\nContent-Disposition: {disposition}\r\n\r\n".encode() + content + b"\r\n"
        body += f"--{boundary}--\r\n".encode()
        return body, {"Content-Type": f"multipart/form-data; boundary={boundary}"}

    def test_raw_import_creates_an_even_sized_session_and_leaves_no_staging(self):
        resp = self.post("/api/upload?track=import&session_name=%D7%99%D7%95%D7%A0%D7%99%20%2F..%2F%24x",
                         self.clip.read_bytes(), headers={"Content-Type": "application/octet-stream"})
        self.assertEqual(resp[0], 200, resp[2])
        name = self.json(resp)["session"]
        self.assertNotIn("/", name)
        self.assertFalse(name.startswith("."))
        session = self.root / name
        self.assertTrue(session.resolve().parent == self.root.resolve())
        video, _, _ = S.streams(session / "screen.mov")
        self.assertEqual((video["width"] % 2, video["height"] % 2, video["pix_fmt"]), (0, 0, "yuv420p"))
        self.assertTrue((session / "mic.wav").is_file() and (session / "edit.json").is_file())
        self.assertTrue((session / W.PREVIEW_FILE).is_file(), "browser preview must be built during upload")
        self.assertTrue(S.has_faststart(session / W.PREVIEW_FILE))
        self.assertEqual(self.incoming(), [])

    def test_multipart_with_traversal_filenames_stays_inside_staging(self):
        body, headers = self.multipart([("file", "../../../evil.mp4", self.clip.read_bytes()),
                                        ("session_name", None, b"mp"), ("layout", None, b"side")])
        before = {p.name for p in self.base.iterdir()}
        resp = self.post("/api/upload", body, headers=headers)
        self.assertEqual(resp[0], 200, resp[2])
        self.assertEqual({p.name for p in self.base.iterdir()}, before)
        self.assertFalse((self.base.parent / "evil.mp4").exists())
        self.assertEqual(json.loads((self.root / self.json(resp)["session"] / "edit.json").read_text())["layout"], "side")
        self.assertEqual(self.incoming(), [])

    def test_garbage_and_playlist_uploads_fail_cleanly(self):
        for content in (b"not a video at all" * 50,
                        b"#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXTINF:1,\nfile:///etc/passwd\n#EXT-X-ENDLIST\n",
                        b"ffconcat version 1.0\nfile '/etc/passwd'\n"):
            before = sorted(p.name for p in self.root.iterdir())
            status, _, body = self.post("/api/upload?track=import", content,
                                        headers={"Content-Type": "application/octet-stream"})
            self.assertNotEqual(status, 200, body)
            self.assertNotIn(b"root:", body)
            self.assertEqual(sorted(p.name for p in self.root.iterdir()), before)
            self.assertEqual(self.incoming(), [])

    def test_truncated_multipart_is_rejected_and_cleaned_up(self):
        body, headers = self.multipart([("file", "a.mp4", b"x" * 5000)])
        status = self.post("/api/upload", body[:-60], headers=headers)[0]
        self.assertGreaterEqual(status, 400)
        self.assertEqual(self.incoming(), [])


class MultipartParser(unittest.TestCase):
    def test_split_boundaries_and_binary_content(self):
        import io
        boundary = "BOUND"
        payload = os.urandom(3 * 1024 * 1024 + 17)
        raw = (b"--BOUND\r\nContent-Disposition: form-data; name=\"mic\"; filename=\"a.wav\"\r\n\r\n" + payload +
               b"\r\n--BOUND\r\nContent-Disposition: form-data; name=\"mode\"\r\n\r\nrecord\r\n--BOUND--\r\n")
        staging = S.tmpdir()
        files, fields = W.parse_multipart_to_dir(io.BytesIO(raw), f"multipart/form-data; boundary={boundary}",
                                                 len(raw), staging)
        self.assertEqual(files["mic"].read_bytes(), payload)
        self.assertEqual(fields, {"mode": "record"})
        self.assertTrue(files["mic"].resolve().is_relative_to(staging.resolve()))

    def test_missing_boundary_and_oversized_field(self):
        import io
        with self.assertRaises(W.RequestError):
            W.parse_multipart_to_dir(io.BytesIO(b""), "multipart/form-data", 0, S.tmpdir())
        raw = b'--B\r\nContent-Disposition: form-data; name="x"\r\n\r\n' + b"a" * (2 * 1024 * 1024) + b"\r\n--B--\r\n"
        with self.assertRaises(W.RequestError):
            W.parse_multipart_to_dir(io.BytesIO(raw), "multipart/form-data; boundary=B", len(raw), S.tmpdir())


class PureHelpers(unittest.TestCase):
    def test_session_name_and_relpath_validation(self):
        root = S.tmpdir()
        (root / "ok").mkdir()
        self.assertEqual(W.valid_session_dir(root, "ok"), root / "ok")
        for bad in ("", ".", "..", ".x", "a/b", "a\\b", "a:b", "a\0b", "missing"):
            with self.assertRaises(W.RequestError, msg=bad):
                W.valid_session_dir(root, bad)

    def test_unique_session_dir_sanitises_names(self):
        root = S.tmpdir()
        self.assertEqual(W.unique_session_dir(root, "../../etc/pass wd").parent, root)
        self.assertEqual(W.unique_session_dir(root, "יוני / שלום").name, "יוני-שלום")
        (root / "x").mkdir()
        self.assertEqual(W.unique_session_dir(root, "x").name, "x-2")
        self.assertRegex(W.unique_session_dir(root, "...").name, r"^\d{4}-\d\d-\d\d_")

    def test_page_never_puts_html_escaped_data_inside_a_javascript_string(self):
        # &#39; is decoded by the browser *before* the attribute is run as script, so escapeHtml()
        # does not protect `onclick="f('${value}')"`; data must travel through data-* attributes.
        import re
        offenders = re.findall(r"""on\w+="[^"]*'\$\{escapeHtml\(""", W.PAGE)
        self.assertEqual(offenders, [])

    def test_stale_upload_staging_is_removed_at_start(self):
        root = S.tmpdir()
        old = root / ".incoming" / "up-old"
        new = root / ".incoming" / "up-new"
        for d in (old, new):
            (d).mkdir(parents=True)
            (d / "big.bin").write_bytes(b"x")
        long_ago = time.time() - 7200
        os.utime(old, (long_ago, long_ago))
        saved = W.INSTALL_DIR
        W.INSTALL_DIR = root / "none"
        try:
            server = W.StudioServer(0, root)
            server.server_close()
        finally:
            W.INSTALL_DIR = saved
        self.assertFalse(old.exists())
        self.assertTrue(new.exists())

    def test_clip_file_regex_blocks_traversal(self):
        for good in ("clips/social_1.mp4", "clips/a-b.c.mp4"):
            self.assertTrue(W.CLIP_FILE_RE.fullmatch(good))
        for bad in ("../clips/a.mp4", "clips/../a.mp4", "clips/a/b.mp4", "clips/a.mp4\n", "/clips/a.mp4", "clips/a.mov"):
            self.assertFalse(W.CLIP_FILE_RE.fullmatch(bad), bad)

    def test_write_json_is_atomic_and_rejects_nan(self):
        d = S.tmpdir()
        W.write_json(d / "a.json", {"x": "עברית"})
        with self.assertRaises(ValueError):
            W.write_json(d / "a.json", {"x": float("nan")})
        self.assertEqual(json.loads((d / "a.json").read_text(encoding="utf-8")), {"x": "עברית"})
        self.assertEqual([p.name for p in d.iterdir()], ["a.json"])


if __name__ == "__main__":
    unittest.main()
