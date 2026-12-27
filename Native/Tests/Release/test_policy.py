"""Release gate checks. Run from Native, with no signing material."""
from pathlib import Path
import tempfile
import unittest

import release


class ReleasePolicy(unittest.TestCase):
    def test_official_version_and_location(self):
        self.assertEqual(release.build_number("0.3.0"), "1.3.0")
        self.assertEqual(release.build_number("9998.99.99"), "9999.99.99")
        self.assertEqual(release.archive_url("0.3.0"),
                         "https://github.com/narupilot/studio/releases/download/v0.3.0/naru-studio-0.3.0-arm64.zip")
        self.assertTrue((Path("Changes") / (release.version + ".md")).read_text().strip())

    def test_malformed_versions_never_reach_the_gate(self):
        for invalid in ("v0.2.0", "00.2.0", "0.2", "0.2.1.3", "0.2.01", "0.2.0-rc.1",
                        "0.2.0+release", "alpha", "9999.1.0", "0.2.100", "0.100.0"):
            with self.subTest(version=invalid), self.assertRaises(ValueError):
                release.should_publish(invalid, [], [])

    def test_publish_once_and_in_increasing_order(self):
        history = ["v0.2.0", "v0.2.2", "preview-100", "v0.2.10"]
        self.assertTrue(release.should_publish("0.3.0", history, []))
        self.assertTrue(release.should_publish("0.2.11", history, []))
        self.assertFalse(release.should_publish("0.2.10", history, []))
        with self.assertRaisesRegex(ValueError, "downgrade"):
            release.should_publish("0.2.9", history, [])
        with self.assertRaisesRegex(ValueError, "already released"):
            release.should_publish("0.3.0", history, ["v0.2.10"])

    def test_reject_unsigned_or_ambiguous_envelopes(self):
        xml = b"<rss/>"
        header = b"<!-- sparkle-signatures:\nedSignature: " + b"A" * 86 + b"==\nlength: "
        signed_shape = xml + header + b"6\n-->\n"
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            for bad in (xml, xml + header + b"7\n-->\n", signed_shape + b"<rss/>",
                        signed_shape + signed_shape, b"x" * 1_048_577):
                (folder / "appcast.xml").write_bytes(bad)
                with self.assertRaises(ValueError):
                    release.verify_dist(folder, "0.3.0")
