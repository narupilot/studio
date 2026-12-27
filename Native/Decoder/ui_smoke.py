"""Render the native window against a disposable synthetic recording on macOS."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import capnp
import zstandard
import decoder

schema = decoder.schema_dir()
log = capnp.load(str(schema / "log.capnp"), imports=[str(schema), str(schema / "include")])
with tempfile.TemporaryDirectory() as tmp:
    route = Path(tmp) / "synthetic--0"
    route.mkdir()
    fixture = Path(__file__).resolve().parents[1] / "Tests/NaruTests/Fixtures/levels.hevc"
    shutil.copyfile(fixture, route / "fcamera.hevc")
    with (route / "rlog.zst").open("wb") as output:
        with zstandard.ZstdCompressor().stream_writer(output) as stream:
            for i in range(401):
                event = log.Event.new_message()
                event.logMonoTime = 10000000000 + i * 50000000
                event.init("carState").vEgo = i / 20
                stream.write(event.to_bytes())
                index = log.Event.new_message()
                index.logMonoTime = event.logMonoTime + 2000000
                frame = index.init("narrowRoadEncodeIdx")
                frame.segmentNum, frame.segmentId, frame.frameId = 0, i, i + 1
                frame.timestampSof = event.logMonoTime
                frame.timestampEof = event.logMonoTime + 1000000
                stream.write(index.to_bytes())
    env = dict(os.environ, NARU_ROUTE=str(route))
    subprocess.run([".build/debug/Naru", "--check-route"], env=env, timeout=90, check=True)
