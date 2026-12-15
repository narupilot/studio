"""Render the native window against a disposable synthetic log on macOS."""
import os
from pathlib import Path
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
    with (route / "rlog.zst").open("wb") as output:
        with zstandard.ZstdCompressor().stream_writer(output) as stream:
            for i in range(401):
                event = log.Event.new_message()
                event.logMonoTime = 10000000000 + i * 50000000
                event.init("carState").vEgo = i / 20
                stream.write(event.to_bytes())
    env = dict(os.environ, NARU_ROUTE=str(route))
    env.setdefault("NARU_DECODER", str(Path("dist/naru studio.app/Contents/Resources/naru-decoder").resolve()))
    subprocess.run([".build/debug/Naru", "--check-route"], env=env, timeout=90, check=True)
