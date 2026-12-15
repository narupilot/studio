#!/usr/bin/env python3
"""Stream Cereal logs into a queryable SQLite index.

Usage: decoder.py MANIFEST.json OUTPUT.sqlite [DBC]
Manifest: [{"path": "/path/to/rlog.zst", "segment": 0}, ...]
"""
from __future__ import annotations

import argparse
import bz2
import hashlib
import json
import math
import os
from pathlib import Path
import re
import sqlite3
import struct
import sys
import tempfile

import capnp
import zstandard

NUMERIC = {"bool", "int8", "int16", "int32", "int64", "uint8", "uint16", "uint32", "uint64", "float32", "float64"}
CAMERAS = {
    "narrowRoadEncodeIdx": "Road", "wideRoadEncodeIdx": "Wide",
    "cabinEncodeIdx": "Driver", "qNarrowRoadEncodeIdx": "QCamera",
}
GPS = {"gpsLocation", "gpsLocationExternal"}
MAX_FRAME = 128 * 1024 * 1024
BATCH = 12000


def schema_dir() -> Path:
    candidates = [
        Path(getattr(sys, "_MEIPASS", "")) / "resources/schema",
        Path(os.environ.get("NARU_SCHEMA_DIR", "/nonexistent")),
        Path(__file__).resolve().parent / "resources/schema",
        Path(__file__).resolve().parent.parent / "Workers/RLogWorker/resources/schema",
        Path(__file__).resolve().parent.parent.parent / "Workers/RLogWorker/resources/schema",
    ]
    for path in candidates:
        if (path / "log.capnp").is_file():
            return path
    raise ValueError("Cereal schema resources not found; set NARU_SCHEMA_DIR")


class TruncatedFrame(ValueError):
    """A final incomplete message, often seen in interrupted recordings."""


def exact(stream, n, *, eof=False):
    data = bytearray()
    while len(data) < n:
        part = stream.read(n - len(data))
        if not part:
            if eof and not data:
                return None
            raise TruncatedFrame("Truncated Cap'n Proto message")
        data.extend(part)
    return bytes(data)


def read_frame(stream):
    first = exact(stream, 4, eof=True)
    if first is None:
        return None
    n = struct.unpack("<I", first)[0] + 1
    if n > 512:
        raise ValueError("Invalid Cap'n Proto segment count")
    sizes = exact(stream, n * 4)
    words = struct.unpack(f"<{n}I", sizes)
    if not all(words) or sum(words) * 8 + 4 + n * 4 + (4 if n % 2 == 0 else 0) > MAX_FRAME:
        raise ValueError("Invalid or oversized Cap'n Proto message")
    padding = exact(stream, 4 if n % 2 == 0 else 0)
    return first + sizes + padding + exact(stream, sum(words) * 8)


def numeric_plan(schema, depth=0, seen=frozenset()):
    """Compile schema fields once. Skip opaque data, text, enums and recursive types."""
    sid = int(schema.node.id)
    if depth > 7 or sid in seen:
        return ()
    seen = seen | {sid}
    result = []
    for name, field in schema.fields.items():
        if field.proto.which() != "slot":
            continue
        kind = field.proto.slot.type.which()
        union = int(field.proto.discriminantValue) != 65535
        if kind in NUMERIC:
            result.append((name, "number", union, None))
        elif kind == "struct":
            sub = numeric_plan(field.schema, depth + 1, seen)
            if sub:
                result.append((name, "struct", union, sub))
        elif kind == "list":
            element = field.proto.slot.type.list.elementType.which()
            if element in NUMERIC:
                result.append((name, "numbers", union, None))
            elif element == "struct":
                sub = numeric_plan(field.schema.elementType, depth + 1, seen)
                if sub:
                    result.append((name, "structs", union, sub))
    return tuple(result)


def extract_numbers(obj, plan, prefix, full_arrays=False):
    active = None
    for name, kind, union, sub in plan:
        if union:
            if active is None:
                try:
                    active = str(obj.which())
                except capnp.KjException:
                    active = ""
            if name != active:
                continue
        try:
            value = getattr(obj, name)
            path = prefix + "." + name if prefix else name
            if kind == "number":
                value = float(value)
                if math.isfinite(value):
                    yield path, value
            elif kind == "struct":
                yield from extract_numbers(value, sub, path, full_arrays)
            elif kind == "numbers":
                for i, v in enumerate(value):
                    if i >= (64 if full_arrays else 3):
                        break
                    v = float(v)
                    if math.isfinite(v):
                        yield path + "." + str(i), v
            else:
                for i, v in enumerate(value):
                    if i >= (16 if full_arrays else 4):
                        break
                    yield from extract_numbers(v, sub, path + "." + str(i), full_arrays)
        except (capnp.KjException, AttributeError, ValueError, OverflowError):
            continue


# Basic DBC grammar: BO_, SG_, single multiplexor, signed integers and SIG_VALTYPE_.
# Motorola start bits use the DBC sawtooth numbering convention.
BO = re.compile(r"^\s*BO_\s+(\d+)\s+(\w+)\s*:")
SG = re.compile(r'^\s*SG_\s+(\w+)(?:\s+(M|m\d+M?))?\s*:\s*(\d+)\|(\d+)@([01])([+-])\s*\(\s*([^,]+),\s*([^)]+)\)\s*\[[^]]*\]\s*"([^"]*)"')
MUX_RANGE = re.compile(r"^\s*SG_MUL_VAL_\s+(\d+)\s+(\w+)\s+(\w+)\s+([^;]+);")
FLOAT = re.compile(r"^\s*SIG_VALTYPE_\s+(\d+)\s+(\w+)\s*:\s*([12])\s*;")


class DBC:
    def __init__(self, path=None):
        self.messages = {}
        self.units = {}
        self.floats = {}
        self.multiplex_ranges = {}
        if not path:
            return
        current = None
        floats = {}
        for line in Path(path).read_text(encoding="utf-8", errors="replace").splitlines():
            match = BO.match(line)
            if match:
                ident, name = int(match[1]), match[2]
                current = (name, [])
                self.messages[ident & 0x1fffffff] = current
                continue
            match = SG.match(line)
            if match and current:
                name, mux, start, size, endian, sign, factor, offset, unit = match.groups()
                signal = (name, mux, int(start), int(size), int(endian), sign == "-", float(factor), float(offset))
                if 0 < int(size) <= 64:
                    current[1].append(signal)
                    self.units[current[0] + "." + name] = unit
                continue
            match = MUX_RANGE.match(line)
            if match:
                ranges = []
                for part in match[4].split(","):
                    lo, hi = part.strip().split("-", 1)
                    ranges.append((int(lo), int(hi)))
                self.multiplex_ranges[(int(match[1]) & 0x1fffffff, match[2])] = (match[3], ranges)
                continue
            match = FLOAT.match(line)
            if match:
                floats[(int(match[1]) & 0x1fffffff, match[2])] = int(match[3])
        self.floats = floats

    @staticmethod
    def raw(data, start, size, little, signed):
        if little:
            if start + size > len(data) * 8:
                return None
            value = (int.from_bytes(data, "little") >> start) & ((1 << size) - 1)
        else:
            value = 0
            bit = start
            for _ in range(size):
                if bit < 0 or bit >= len(data) * 8:
                    return None
                value = (value << 1) | ((data[bit // 8] >> (bit % 8)) & 1)
                bit = bit + 15 if bit % 8 == 0 else bit - 1
        if signed and value & (1 << (size - 1)):
            value -= 1 << size
        return value

    def decode(self, address, data):
        message = self.messages.get(address)
        if not message:
            return
        name, signals = message
        by_name = {sig[0]: sig for sig in signals}
        root_mux = next((sig[0] for sig in signals if sig[1] == "M"), None)

        def mux_value(name):
            sig = by_name.get(name)
            return self.raw(data, sig[2], sig[3], sig[4], False) if sig else None

        def active(sig, visited=frozenset()):
            signal, multiplex = sig[:2]
            if signal in visited:
                return False
            rule = self.multiplex_ranges.get((address, signal))
            if rule:
                selector, ranges = rule
                value = mux_value(selector)
                parent = by_name.get(selector)
                return (parent is not None and active(parent, visited | {signal}) and value is not None
                        and any(lo <= value <= hi for lo, hi in ranges))
            if multiplex and multiplex.startswith("m"):
                return mux_value(root_mux) == int(multiplex[1:].rstrip("M"))
            return True

        for sig in signals:
            signal, multiplex, start, size, little, signed, factor, offset = sig
            if not active(sig):
                continue
            float_type = getattr(self, "floats", {}).get((address, signal))
            raw = self.raw(data, start, size, little, signed and not float_type)
            if raw is None:
                continue
            if float_type:
                if size != (32 if float_type == 1 else 64):
                    continue
                raw = struct.unpack(">f" if size == 32 else ">d", raw.to_bytes(size // 8, "big"))[0]
            value = raw * factor + offset
            if math.isfinite(value):
                yield name + "." + signal, value


class Index:
    def __init__(self, db):
        self.db = db
        self.samples = []
        self.frames = []
        self.gps = []
        self.can = []
        db.executescript("""
        PRAGMA journal_mode=OFF;
        PRAGMA synchronous=OFF;
        CREATE TABLE samples(path TEXT NOT NULL,t REAL,value REAL NOT NULL,ts INTEGER);
        CREATE TABLE frames(source TEXT NOT NULL,segment INTEGER NOT NULL,ordinal INTEGER NOT NULL,t REAL,frameID INTEGER NOT NULL,ts INTEGER);
        CREATE TABLE geometry(ts INTEGER PRIMARY KEY,lines TEXT NOT NULL);
        CREATE TABLE encoding(source TEXT,segment INTEGER,ordinal INTEGER,publishNS INTEGER,sofNS INTEGER,eofNS INTEGER);
        CREATE TABLE gps(t REAL,lat REAL NOT NULL,lon REAL NOT NULL,ts INTEGER);
        CREATE TABLE can_frames(direction TEXT NOT NULL,bus INTEGER NOT NULL,address INTEGER NOT NULL,data BLOB NOT NULL,t REAL,ts INTEGER);
        CREATE TABLE meta(key TEXT PRIMARY KEY,value TEXT NOT NULL);
        """)
        self.low = None
        self.high = None
        self.count = 0
        self.paths = set()
        self.incomplete = []
        self.invalid_timestamps = 0
        self.regressions = 0

    def sample(self, path, ts, value):
        self.samples.append((path, value, ts))
        self.paths.add(path)
        if len(self.samples) >= BATCH:
            self.flush()

    def flush(self):
        if self.samples:
            self.db.executemany("INSERT INTO samples(path,value,ts) VALUES(?,?,?)", self.samples)
            self.samples.clear()
        if self.frames:
            self.db.executemany("INSERT INTO frames(source,segment,ordinal,frameID,ts) VALUES(?,?,?,?,?)", self.frames)
            self.frames.clear()
        if self.gps:
            self.db.executemany("INSERT INTO gps(lat,lon,ts) VALUES(?,?,?)", self.gps)
            self.gps.clear()
        if self.can:
            self.db.executemany("INSERT INTO can_frames(direction,bus,address,data,ts) VALUES(?,?,?,?,?)", self.can)
            self.can.clear()
        self.db.commit()

    def finish(self, dbc, origin_ns=None, timing=False):
        self.flush()
        if self.low is None:
            raise ValueError("No Cereal events with valid timestamps found")
        origin = self.low if origin_ns is None else origin_ns
        for table in ("samples", "frames", "gps", "can_frames"):
            self.db.execute(f"UPDATE {table} SET t=(ts-?)/1000000000.0", (origin,))
            self.db.execute(f"ALTER TABLE {table} RENAME COLUMN ts TO monoNS")
        self.db.executescript("""
        CREATE INDEX samples_path_time ON samples(path,t);
        CREATE INDEX frames_source_time ON frames(source,t);
        CREATE INDEX gps_time ON gps(t);
        CREATE INDEX can_address_time ON can_frames(direction,bus,address,t);
        CREATE TABLE signals(path TEXT PRIMARY KEY,unit TEXT);
        """)
        self.db.executemany("INSERT INTO signals VALUES(?,?)", (
            (path, dbc.units.get(".".join(path.split(".")[-2:]), "")) for path in sorted(self.paths)
        ))
        self.db.executemany("INSERT INTO meta VALUES(?,?)", [
            ("originNS", str(origin)), ("segmentStartNS", str(self.low)), ("endNS", str(self.high)),
            ("duration", str((self.high - self.low) / 1e9)),
            ("timingOnly", "1" if timing else "0"),
            ("invalidTimestampCount", str(self.invalid_timestamps)),
            ("timestampRegressionCount", str(self.regressions)),
            ("eventCount", str(self.count)), ("schemaVersion", "1"),
            ("incompleteSegments", json.dumps(self.incomplete)),
        ])
        self.db.commit()


def log_stream(file):
    magic = file.read(4)
    file.seek(0)
    if magic[:3] == b"BZh":
        return bz2.BZ2File(file)
    if magic == b"\x28\xb5\x2f\xfd":
        return zstandard.ZstdDecompressor().stream_reader(file, read_across_frames=True)
    if file.name.endswith((".bz2", ".zst")):
        raise ValueError("Invalid compressed log header")
    return file


def model_lines(model):
    lines = {}
    for group in ("position", "laneLines", "roadEdges"):
        data = getattr(model, group, None)
        if data is None:
            continue
        for i, line in enumerate([data] if group == "position" else data):
            if i >= 8:
                break
            points = [[x,y,z] for x,y,z in zip(line.x, line.y, line.z)
                      if all(math.isfinite(v) for v in (x,y,z))]
            if points:
                lines[group+str(i)] = points[:128]
    return json.dumps(lines, separators=(",",":"))


def process(manifest, output, dbc_path=None, full_arrays=False, *, timing=False, origin_ns=None):
    if origin_ns is not None and (type(origin_ns) is not int or not 0 <= origin_ns <= 2**63 - 1):
        raise ValueError("Origin must be a nonnegative SQLite-range nanosecond integer")
    schema_path = schema_dir()
    schema = capnp.load(str(schema_path / "log.capnp"), imports=[str(schema_path), str(schema_path / "include")])
    dbc = DBC(None if timing else dbc_path)
    plans = {}
    output = Path(output).resolve()
    output.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=output.name + ".", suffix=".partial", dir=output.parent)
    os.close(fd)
    db = None
    try:
        db = sqlite3.connect(tmp)
        index = Index(db)
        index.db.execute("INSERT INTO meta VALUES(?,?)", ("schemaHash", hashlib.sha256(
            b"".join(p.read_bytes() for p in sorted(schema_path.glob("*.capnp")))).hexdigest()))
        if dbc_path:
            index.db.execute("INSERT INTO meta VALUES(?,?)", ("dbcHash", hashlib.sha256(Path(dbc_path).read_bytes()).hexdigest()))
        for entry in manifest:
            path = Path(entry["path"]).expanduser()
            segment = int(entry["segment"])
            starting_count = index.count
            previous_ts = None
            with path.open("rb") as compressed, log_stream(compressed) as stream:
                while True:
                    try:
                        frame = read_frame(stream)
                    except TruncatedFrame:
                        if index.count == starting_count:
                            raise
                        index.incomplete.append(segment)
                        print(f"Segment {segment} has a truncated final frame", file=sys.stderr, flush=True)
                        break
                    if frame is None:
                        break
                    with schema.Event.from_bytes(frame) as event:
                        ts = int(event.logMonoTime)
                        index.count += 1
                        if ts <= 0 or ts > 2**63 - 1:
                            index.invalid_timestamps += 1
                            continue
                        if previous_ts is not None and ts < previous_ts:
                            index.regressions += 1
                        previous_ts = ts
                        index.low = ts if index.low is None else min(index.low, ts)
                        index.high = ts if index.high is None else max(index.high, ts)
                        try:
                            service = str(event.which())
                        except capnp.KjException:
                            continue
                        if not event.valid:
                            continue
                        if service in ("initData", "carParams"):
                            fields = ("deviceType", "version", "gitCommit", "gitBranch") if service == "initData" else ("carFingerprint",)
                            payload = getattr(event, service)
                            for key in fields:
                                try:
                                    value = str(getattr(payload, key)).strip()
                                except (capnp.KjException, UnicodeError, AttributeError):
                                    continue
                                if value and value != "unknown":
                                    db.execute("INSERT OR IGNORE INTO meta VALUES(?,?)", (key, value[:200]))
                        if service in CAMERAS:
                            idx = getattr(event, service)
                            sof, eof = int(idx.timestampSof), int(idx.timestampEof)
                            db.execute("INSERT INTO encoding VALUES(?,?,?,?,?,?)",
                                       (CAMERAS[service],int(idx.segmentNum),int(idx.segmentId),ts,
                                        sof if sof <= 2**63 - 1 else None, eof if eof <= 2**63 - 1 else None))
                            if not sof or sof > 2**63 - 1:
                                db.execute("INSERT OR IGNORE INTO meta VALUES('captureFallback','1')")
                                capture = ts
                            else:
                                capture = sof
                            index.frames.append((CAMERAS[service], int(idx.segmentNum), int(idx.segmentId), int(idx.frameId), capture))
                        elif service in GPS:
                            loc = getattr(event, service)
                            lat, lon = float(loc.latitude), float(loc.longitude)
                            if loc.hasFix and math.isfinite(lat) and math.isfinite(lon) and -90 <= lat <= 90 and -180 <= lon <= 180:
                                index.gps.append((lat, lon, ts))
                        elif timing:
                            # Timing pass keeps metadata, camera indexes and GPS only.
                            continue
                        elif service in ("can", "sendcan"):
                            for packet in getattr(event, service):
                                address, bus, data = int(packet.address), int(packet.src), bytes(packet.dat)
                                index.can.append((service, bus, address, data, ts))
                                for name, value in dbc.decode(address, data):
                                    index.sample(f"{service}.{int(packet.src)}.{name}", ts, value)
                        else:
                            if service == "modelV2":
                                db.execute("INSERT OR REPLACE INTO geometry VALUES(?,?)", (ts, model_lines(event.modelV2)))
                            if service not in plans:
                                field = schema.Event.schema.fields.get(service)
                                plan = ()
                                if field and field.proto.which() == "slot":
                                    kind = field.proto.slot.type.which()
                                    if kind == "struct":
                                        plan = ((service, "struct", False, numeric_plan(field.schema)),)
                                    elif kind == "list":
                                        element = field.proto.slot.type.list.elementType.which()
                                        if element == "struct":
                                            plan = ((service, "structs", False, numeric_plan(field.schema.elementType)),)
                                        elif element in NUMERIC:
                                            plan = ((service, "numbers", False, None),)
                                plans[service] = plan
                            for name, value in extract_numbers(event, plans[service], "", full_arrays):
                                index.sample(name, ts, value)
                        if len(index.frames) + len(index.gps) + len(index.can) >= BATCH:
                            index.flush()
            print(f"Indexed segment {segment}", file=sys.stderr, flush=True)
        index.finish(dbc, origin_ns=origin_ns, timing=timing)
        db.close()
        db = None
        os.replace(tmp, output)
    finally:
        if db is not None:
            db.close()
        if os.path.exists(tmp):
            os.unlink(tmp)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("manifest")
    parser.add_argument("output")
    parser.add_argument("dbc", nargs="?")
    parser.add_argument("--full-arrays", action="store_true", help="Index up to 64 numeric / 16 struct list elements instead of 3 / 4")
    parser.add_argument("--timing", action="store_true", help="Index bounds, metadata, camera timing and GPS without samples, CAN or geometry")
    parser.add_argument("--origin-ns", type=int, help="Canonical monotonic nanosecond origin for relative times")
    args = parser.parse_args()
    try:
        manifest = json.loads(Path(args.manifest).read_text())
        if not isinstance(manifest, list) or not manifest:
            raise ValueError("Manifest must be a nonempty array")
        process(manifest, args.output, args.dbc, args.full_arrays, timing=args.timing, origin_ns=args.origin_ns)
        return 0
    except (OSError, ValueError, KeyError, TypeError, sqlite3.Error, capnp.KjException, zstandard.ZstdError) as exc:
        print(f"Decoder: {exc}", file=sys.stderr, flush=True)
        return 2


if __name__ == "__main__":
    sys.exit(main())
