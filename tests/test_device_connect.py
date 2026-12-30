# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Offline device tests. Never inspect a host disk or contact a server."""
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts/installer"))
import elden_diagnostics as diagnostics
from elden_setup_server import EldenSetupServer


class DeviceConnect(unittest.TestCase):
    def test_smem_vector(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            (root / "soc_id").write_text("639")
            serial = root / "serial_number"
            serial.write_text("305419896\n")
            self.assertEqual(diagnostics.soc_digest(root),
                             "sm8750-v1-24952f8f98f4a97b3b5f2a34859aaf4a0308d5b180b57f499181f5c486ca1544")
            for invalid in ("", "0", "-1", "0x12345678", "+2", "2_1", "4294967295", "4294967296"):
                serial.write_text(invalid)
                self.assertIsNone(diagnostics.soc_digest(root))

    def test_consent(self):
        for toggle, action, expected in [(False, "diagnostic_continue", False), (True, "diagnostic_skip", False),
                                          (True, "diagnostic_continue", True)]:
            messages = []
            server = EldenSetupServer(lambda line: messages.append(json.loads(line)), async_net=False)
            server.mark = lambda: None
            server.ask_diagnostics = True
            server._after_wifi({"screen": "confirm"})
            self.assertFalse(messages[-1]["checked"])
            if toggle:
                server.handle({"action": "diagnostic_toggle"})
            server.handle({"action": action})
            self.assertEqual(messages[-1]["screen"], "confirm")
            self.assertEqual(server.consent, expected)
            server.handle({"action": "diagnostic_stop"})
            self.assertFalse(server.consent)

    def test_redaction_and_cancellation(self):
        with patch.object(diagnostics, "snapshot", return_value={"partitions": []}), \
             patch.object(diagnostics.http.client, "HTTPSConnection") as https, \
             patch.object(diagnostics.threading.Thread, "start", lambda thread: thread.run()), \
             patch.object(diagnostics.threading.Thread, "join"), \
             patch.object(diagnostics.threading.Thread, "is_alive", return_value=False):
            report = diagnostics.Report("synthetic", "install", "macos", 0, 0)
            report.mark("check")
            report.mark("download")
            report.finish("failed", ValueError("/secret/raw"))
            data = json.loads(https.return_value.request.call_args.args[2])
            self.assertEqual(data["error"], "validation")
            self.assertEqual(data["code"], "download.validation")
            self.assertEqual(data["initial"], "before")
            self.assertEqual(data["timeline"][0]["end"], data["timeline"][1]["start"])
            self.assertEqual(diagnostics.versions({"version": "dev", "assets": "https://host/v1.0.4-elden/"}),
                             (None, "v1.0.4-elden"))
            self.assertNotIn("secret", json.dumps(data))
            report.cancel.set()
            report.finish("failed")
            https.assert_called_once()
