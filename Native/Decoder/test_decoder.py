"""Synthetic fixtures only. Run with the decoder's pycapnp/zstandard environment."""
import io
import json
from pathlib import Path
import sqlite3
import struct
import tempfile
import unittest
from unittest.mock import patch

import capnp
import zstandard

import decoder


class DecoderTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        d = decoder.schema_dir()
        cls.schema = capnp.load(str(d / "log.capnp"), imports=[str(d), str(d / "include")])

    def event(self, ts, service):
        event = self.schema.Event.new_message()
        event.logMonoTime = ts
        return event, event.init(service, 1) if service == "can" else event.init(service)

    def test_stream_index(self):
        init, info = self.event(10_000_000_000, "initData")
        info.version = "test-version"
        e1, car = self.event(10_000_000_000, "carState")
        car.vEgo = 12.5
        e2, cam = self.event(11_000_000_000, "narrowRoadEncodeIdx")
        cam.frameId = 42
        cam.segmentNum = 7
        cam.segmentId = 3
        cam.timestampSof = 10_900_000_000
        e3, gps = self.event(12_000_000_000, "gpsLocationExternal")
        gps.hasFix = True
        gps.latitude = 37.5
        gps.longitude = 127.0
        e4, can = self.event(13_000_000_000, "can")
        packet = can[0]
        packet.address = 123
        packet.src = 2
        packet.dat = b"\x0a\x00"
        e5, model = self.event(14_000_000_000, "modelV2")
        model.position.x = [1.0, 2.0, 3.0, 4.0]
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            log = root / "synthetic.zst"
            log.write_bytes(zstandard.ZstdCompressor().compress(
                b"".join(e.to_bytes() for e in [init, e1, e2, e3, e4, e5]) + b"\x00\x00"
            ))
            dbc = root / "synthetic.dbc"
            dbc.write_text('BO_ 123 TEST: 2 ECU\n SG_ Speed : 0|8@1+ (0.5,1) [0|255] "km/h" ECU\n')
            out = root / "out.sqlite"
            decoder.process([{"path": str(log), "segment": 7}], out, dbc)
            with sqlite3.connect(out) as db:
                self.assertEqual(db.execute("SELECT t,value FROM samples WHERE path='carState.vEgo'").fetchone(), (0.0, 12.5))
                self.assertEqual(db.execute("SELECT source,segment,ordinal,t,frameID FROM frames").fetchone(),
                                 ("Road", 7, 3, 0.9, 42))
                self.assertEqual(db.execute("SELECT t,lat,lon FROM gps").fetchone(), (2.0, 37.5, 127.0))
                self.assertEqual(db.execute("SELECT t,value FROM samples WHERE path='can.2.TEST.Speed'").fetchone(), (3.0, 6.0))
                self.assertEqual(db.execute("SELECT direction,bus,address,data,monoNS FROM can_frames").fetchone(),
                                 ("can", 2, 123, b"\x0a\x00", 13_000_000_000))
                self.assertEqual(db.execute("SELECT value FROM samples WHERE path='modelV2.position.x.2'").fetchone(), (3.0,))
                self.assertIsNone(db.execute("SELECT value FROM samples WHERE path='modelV2.position.x.3'").fetchone())
                meta = dict(db.execute("SELECT key,value FROM meta"))
                self.assertEqual(meta["version"], "test-version")
                self.assertEqual(meta["originNS"], "10000000000")
                self.assertEqual(meta["duration"], "4.0")
                self.assertEqual(json.loads(meta["incompleteSegments"]), [7])

    def test_timing_and_full_share_origin_without_reordering(self):
        car_event, car = self.event(13_000_000_000, "carState")
        car.vEgo = 12.5
        cam_event, cam = self.event(11_000_000_000, "narrowRoadEncodeIdx")
        cam.segmentNum, cam.segmentId, cam.frameId = 4, 2, 99
        cam.timestampSof = 10_900_000_000
        gps_event, gps = self.event(12_000_000_000, "gpsLocationExternal")
        gps.hasFix, gps.latitude, gps.longitude = True, 37.5, 127.0
        model_event, _ = self.event(12_500_000_000, "modelV2")
        zero_event, _ = self.event(0, "carState")
        overflow_event, _ = self.event(2**63, "carState")
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            log = root / "events.zst"
            log.write_bytes(zstandard.ZstdCompressor().compress(b"".join(
                event.to_bytes() for event in
                [car_event, cam_event, gps_event, model_event, zero_event, overflow_event]
            )))
            manifest = [{"path": str(log), "segment": 4}]
            full, timing = root / "full.sqlite", root / "timing.sqlite"
            decoder.process(manifest, full, origin_ns=12_000_000_000)
            with patch.object(decoder, "numeric_plan", side_effect=AssertionError("numeric work")),                  patch.object(decoder, "model_lines", side_effect=AssertionError("geometry work")):
                decoder.process(manifest, timing, timing=True, origin_ns=12_000_000_000)
            with sqlite3.connect(full) as a, sqlite3.connect(timing) as b:
                for db in (a, b):
                    meta = dict(db.execute("SELECT key,value FROM meta"))
                    self.assertEqual(meta["originNS"], "12000000000")
                    self.assertEqual(meta["segmentStartNS"], "11000000000")
                    self.assertEqual(meta["endNS"], "13000000000")
                    self.assertEqual(meta["invalidTimestampCount"], "2")
                    self.assertEqual(meta["timestampRegressionCount"], "1")
                    self.assertEqual(db.execute("SELECT t,monoNS FROM frames").fetchone(), (-1.1, 10_900_000_000))
                    self.assertEqual(db.execute("SELECT t,monoNS FROM gps").fetchone(), (0.0, 12_000_000_000))
                for table in ("frames", "encoding", "gps"):
                    self.assertEqual(a.execute("SELECT * FROM " + table).fetchall(),
                                     b.execute("SELECT * FROM " + table).fetchall())
                self.assertGreater(a.execute("SELECT count(*) FROM samples").fetchone()[0], 0)
                for table in ("samples", "geometry", "can_frames", "signals"):
                    self.assertEqual(b.execute("SELECT count(*) FROM " + table).fetchone()[0], 0)

    def test_origin_validation_and_no_valid_timestamps(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            event, _ = self.event(0, "carState")
            log = root / "zero.zst"
            log.write_bytes(zstandard.ZstdCompressor().compress(event.to_bytes()))
            manifest = [{"path": str(log), "segment": 0}]
            for origin in (-1, 2**63, True):
                with self.assertRaises(ValueError):
                    decoder.process(manifest, root / "bad.sqlite", origin_ns=origin)
            with self.assertRaisesRegex(ValueError, "valid timestamps"):
                decoder.process(manifest, root / "bad.sqlite", timing=True)
            self.assertFalse((root / "bad.sqlite").exists())

    def test_dbc_endianness_mux_and_sign(self):
        with tempfile.TemporaryDirectory() as directory:
            dbc = Path(directory) / "test.dbc"
            dbc.write_text(
                'BO_ 100 MSG: 2 ECU\n'
                ' SG_ Mode M : 0|2@1+ (1,0) [0|3] "" ECU\n'
                ' SG_ Signed m1 : 15|8@0- (2,1) [-256|255] "u" ECU\n'
                ' SG_ Other m2 : 8|8@1+ (1,0) [0|255] "" ECU\n'
            )
            values = dict(decoder.DBC(dbc).decode(100, b"\x01\xfe"))
            self.assertEqual(values, {"MSG.Mode": 1.0, "MSG.Signed": -3.0})

    def test_extended_multiplexing(self):
        with tempfile.TemporaryDirectory() as directory:
            dbc = Path(directory) / "extended.dbc"
            dbc.write_text(
                'BO_ 200 MSG: 3 ECU\n'
                ' SG_ Root M : 0|2@1+ (1,0) [0|3] "" ECU\n'
                ' SG_ Sub m1M : 2|2@1+ (1,0) [0|3] "" ECU\n'
                ' SG_ Value m2 : 8|8@1+ (1,0) [0|255] "" ECU\n'
                'SG_MUL_VAL_ 200 Value Sub 1-2;\n'
            )
            decoded = dict(decoder.DBC(dbc).decode(200, bytes([5, 42, 0])))
            self.assertEqual(decoded, {"MSG.Root": 1.0, "MSG.Sub": 1.0, "MSG.Value": 42.0})
            decoded = dict(decoder.DBC(dbc).decode(200, bytes([1, 42, 0])))
            self.assertNotIn("MSG.Value", decoded)

    def test_failure_does_not_replace_existing_index(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            log = root / "invalid.zst"
            log.write_bytes(zstandard.ZstdCompressor().compress(struct.pack("<I", 999)))
            out = root / "existing.sqlite"
            out.write_bytes(b"existing")
            with self.assertRaises(ValueError):
                decoder.process([{"path": str(log), "segment": 0}], out)
            self.assertEqual(out.read_bytes(), b"existing")
            self.assertFalse(list(root.glob("*.partial")))


if __name__ == "__main__":
    unittest.main()
