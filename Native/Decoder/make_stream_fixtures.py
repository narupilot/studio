"""Generate small non-personal transport-independent reader regression fixtures."""
from pathlib import Path
import bz2
import capnp
import zstandard
import decoder

schema = decoder.schema_dir()
log = capnp.load(str(schema / "log.capnp"), imports=[str(schema), str(schema / "include")])
folder = Path(__file__).resolve().parents[1] / "Tests/NaruTests/Fixtures"
folder.mkdir(exist_ok=True)


def piece(segment):
    header = log.Event.new_message()
    # Same old timestamp across every segment, as in the public replay route.
    header.logMonoTime = 9_999_000_000
    header.init("initData").version = "test"
    data = header.to_bytes()
    origin = 10_000_000_000 + segment * 60_000_000_000
    for i in range(6):
        event = log.Event.new_message()
        event.logMonoTime = origin + i * 10_000_000
        state = event.init("carState")
        state.vEgo = i + segment * 6
        state.aEgo = 0.25
        state.brakePressed = i == 4
        state.init("cruiseState").speed = 17.5
        event.valid = i != 3
        data += event.to_bytes()
    index = log.Event.new_message()
    index.logMonoTime = origin + 51_000_000
    frame = index.init("narrowRoadEncodeIdx")
    frame.segmentNum = segment
    frame.segmentId = 0
    frame.frameId = 101 + segment
    frame.timestampSof = origin + 28_000_000
    frame.timestampEof = origin + 31_000_000
    data += index.to_bytes()
    last = log.Event.new_message()
    last.logMonoTime = origin + 1_000_000_000
    packet = last.init("can", 1)[0]
    packet.address = 1234
    packet.src = 2
    packet.dat = bytes([67, 17])
    return data + last.to_bytes()


for n in range(5):
    (folder / f"{n}.zst").write_bytes(zstandard.ZstdCompressor(level=5).compress(piece(n)))
(folder / "raw").write_bytes(piece(0))
(folder / "qlog.bz2").write_bytes(bz2.compress(piece(0)))
(folder / "joined.bz2").write_bytes(bz2.compress(piece(0)) + bz2.compress(piece(1)))
