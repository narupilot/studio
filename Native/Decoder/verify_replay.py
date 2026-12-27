"""Independently check a real-time Workbench run against the public Replay log.

Read-only and deliberately limited to this one complete public test route.
The application and the official bundle do not use this Python reader.
"""
import argparse
from pathlib import Path

import capnp
import decoder


def captures(folder):
    schema = decoder.schema_dir()
    log = capnp.load(str(schema / "log.capnp"), imports=[str(schema), str(schema / "include")])
    origin = 429_534_365_231_386
    expected = []
    events = 0
    for segment in range(16):
        path = folder / f"0000010a--a51155e496--{segment}" / "rlog.zst"
        ordinal = 0
        with path.open("rb") as source, decoder.log_stream(source) as stream:
            while raw := decoder.read_frame(stream):
                events += 1
                with log.Event.from_bytes(raw) as event:
                    if not event.valid or event.which() != "narrowRoadEncodeIdx":
                        continue
                    index = event.narrowRoadEncodeIdx
                    if (index.segmentNum, index.segmentId, index.frameId) != (segment, ordinal, len(expected) + 2):
                        raise ValueError(f"Unexpected source sequence at segment {segment}, offset {ordinal}")
                    expected.append(index.timestampSof - origin)
                    ordinal += 1
    if events != 1_293_700 or len(expected) != 18_482:
        raise ValueError("Incomplete source material")
    return expected


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("route", type=Path)
    parser.add_argument("report", type=Path)
    args = parser.parse_args()
    expected = captures(args.route)
    actual = [int(line) for line in args.report.read_text().splitlines()]
    if actual != expected:
        missing = set(expected).difference(actual)
        extra = set(actual).difference(expected)
        raise SystemExit(f"Frame order mismatch: {len(actual)} entries, {len(missing)} missing, "
                         f"{len(extra)} unexpected, {len(actual) - len(set(actual))} duplicates")
    print(f"PASS · {len(actual)} camera timestamps match in order, including all 15 boundaries")


if __name__ == "__main__":
    main()
