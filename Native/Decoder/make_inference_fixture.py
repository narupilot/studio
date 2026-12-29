"""Generate a deterministic, synthetic perception stream for reader tests."""
from pathlib import Path
import capnp
import zstandard
import decoder

schema = decoder.schema_dir()
log = capnp.load(str(schema / "log.capnp"), imports=[str(schema), str(schema / "include")])
events = []
origin = 10_000_000_000


def event(service, ms, valid=True):
    e = log.Event.new_message()
    e.logMonoTime = origin + ms * 1_000_000
    e.valid = valid
    payload = e.init(service)
    events.append(e)
    return payload


event("narrowRoadCameraState", 0).sensor = "ar0231"
event("wideRoadCameraState", 1).sensor = "ox03c10"
event("carParams", 2).openpilotLongitudinalControl = True
state = event("selfdriveState", 3)
state.state = "enabled"
state.enabled = True
event("carOutput", 4).init("actuatorsOutput").torque = -0.9
car = event("carState", 5)
car.canValid = True
car.vEgo = 16
car.aEgo = 0.75
cal = event("extrinsicsCalibration", 10)
cal.calStatus = "calibrated"
cal.rpyCalib = [0.01, 0.02, 0.03]
cal.wideFromDeviceEuler = [0.04, 0.05, 0.06]
cal.height = [1.4]
model = event("modelV2", 30)
model.frameId = 101
model.frameIdExtra = 202
model.laneLineProbs = [0.2, 0.95, 0.15, 0.8]
model.roadEdgeStds = [0.3, 0.4]
model.init("position").x = [0, 8, 12]
model.position.y = [0, 0.5, 1]
model.position.z = [0, 0, 0]
model.init("acceleration").x = [1, 0, -1]
model.init("velocity").x = [12, 4, 0]
leads = model.init("leadsV3", 6)
for i in range(6):
    lead = leads[i]
    lead.prob = 0.5 + i * 0.05
    lead.probTime = 0.5
    lead.x = [10 + i, 11 + i, 12 + i]
    lead.y = [i, i + 0.25, i + 0.5]
    lead.t = [0, 1, 2]
    lead.a = [-1, 0, 1]
# Bad initial probability is discarded. A non-increasing time ends the path.
leads[4].prob = 2
leads[5].t = [0, 1, 0]
radar = event("radarState", 40)
radar.mdMonoTime = origin + 30_000_000
for name, track, distance, left in [("leadOne", 7, 20, 1), ("leadTwo", 8, 30, -2)]:
    lead = getattr(radar, name)
    lead.present = True
    lead.radar = True
    lead.radarTrackId = track
    lead.dRel = distance
    lead.yRel = left
    lead.vRel = -3
    lead.vLeadK = 13
    lead.aLeadK = -0.5
tracks = event("radarTracks", 45).init("points", 3)
for p, track, distance in zip(tracks, [7, 8, 9], [20, 30, 12]):
    p.trackId = track
    p.dRel = distance
    p.yRel = 1
    p.vRel = -1
event("extrinsicsCalibration", 60, valid=False)
event("radarState", 70, valid=False)
event("modelV2", 80, valid=False)
bad = event("radarTracks", 90)
bad.init("errors").radarFault = True
event("carState", 92, valid=False)
event("selfdriveState", 94, valid=False)
event("carOutput", 96, valid=False)
event("carState", 100).vEgo = 3

folder = Path(__file__).resolve().parents[1] / "Tests/NaruTests/Fixtures"
data = b"".join(e.to_bytes() for e in events)
(folder / "inference.zst").write_bytes(zstandard.ZstdCompressor(level=5).compress(data))
