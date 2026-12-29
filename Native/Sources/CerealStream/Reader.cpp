#include "CerealStream.h"
#include "Input.hpp"
// cereal contains an enum member named DEBUG.
#undef DEBUG
#include "log.capnp.h"
#include <capnp/dynamic.h>
#include <capnp/serialize.h>
#include <algorithm>
#include <cmath>
#include <sstream>
#include <unordered_map>
#include <unordered_set>
#include <vector>

namespace {
using namespace capnp;
using Event = cereal::Event;
using Value = DynamicValue::Reader;

struct Path {
    std::string name;
    std::vector<std::string> components;

    void emit(Value value, int64_t t, const NaruOutput& sink) const {
        for (const auto& component : components) {
            if (value.getType() == DynamicValue::STRUCT) {
                auto object = value.as<DynamicStruct>();
                KJ_IF_MAYBE(field, object.getSchema().findFieldByName(component.c_str())) {
                    if (!object.has(*field)) return;
                    value = object.get(*field);
                } else { return; }
            } else if (value.getType() == DynamicValue::LIST) {
                auto list = value.as<DynamicList>();
                if (component.empty() || component.size() > 6 ||
                    component.find_first_not_of("0123456789") != std::string::npos) return;
                auto i = std::stoul(component);
                if (i >= list.size()) return;
                value = list[static_cast<unsigned>(i)];
            } else { return; }
        }
        double n;
        switch (value.getType()) {
            case DynamicValue::BOOL: n = value.as<bool>() ? 1 : 0; break;
            case DynamicValue::INT:
            case DynamicValue::UINT:
            case DynamicValue::FLOAT: n = value.as<double>(); break;
            default: return;
        }
        if (std::isfinite(n)) sink.sample(sink.context, name.c_str(), t, n);
    }
};

struct Service {
    std::string name;
    std::vector<Path> selected;
    unsigned seen = 0;
};

// Discover available paths on actual payloads. Bound list expansion independently
// of lookup, so an explicitly bound higher ordinal can still be requested.
void discover(Value value, const std::string& name, int depth, unsigned& budget,
              std::unordered_set<std::string>& known, const NaruOutput& sink) {
    if (!budget || depth > 9 || known.size() >= 16384) return;
    --budget;
    switch (value.getType()) {
        case DynamicValue::STRUCT: {
            auto obj = value.as<DynamicStruct>();
            for (auto field : obj.getSchema().getFields()) {
                if (!budget) return;
                if (obj.has(field)) {
                    auto path = name + "." + field.getProto().getName().cStr();
                    discover(obj.get(field), path, depth + 1, budget, known, sink);
                }
            }
            break;
        }
        case DynamicValue::LIST: {
            auto list = value.as<DynamicList>();
            for (unsigned i = 0; i < std::min(list.size(), 8u) && budget; ++i)
                discover(list[i], name + "." + std::to_string(i), depth + 1, budget, known, sink);
            break;
        }
        case DynamicValue::INT:
        case DynamicValue::UINT:
        case DynamicValue::FLOAT:
        case DynamicValue::BOOL:
            if (known.insert(name).second) sink.path(sink.context, name.c_str());
            break;
        default: break;
    }
}

void copyError(char *error, size_t size, const char *message) {
    if (error && size) snprintf(error, size, "%s", message);
}
}

struct NaruLog {
    Input input;
    NaruOutput sink;
    NaruBounds bounds{};
    int64_t previous = 0;
    int sensors[2] = {-1, -1};
    std::vector<uint64_t> words;
    std::unordered_map<std::string, std::vector<Path>> selections;
    std::unordered_map<uint16_t, Service> services;
    std::unordered_set<std::string> known;

    NaruLog(const char *file, const char *paths, NaruOutput output): input(file), sink(output) {
        std::istringstream lines(paths);
        std::string name;
        while (std::getline(lines, name)) {
            if (name.size() > 512 || name.empty()) continue;
            Path path{name, {}};
            std::istringstream split(name);
            std::string service, component;
            std::getline(split, service, '.');
            while (std::getline(split, component, '.')) path.components.push_back(component);
            if (!path.components.empty()) selections[service].push_back(std::move(path));
        }
    }

    bool truncated() {
        if (!bounds.count) throw std::runtime_error("첫 로그 메시지가 불완전합니다.");
        bounds.truncated = 1;
        return false;
    }

    bool next() {
        // Standard, unpacked, little-endian Cap'n Proto message framing.
        uint32_t header[514];
        size_t first = input.read(header, 4);
        if (!first) return false;
        if (first != 4) return truncated();
        if (header[0] >= 512) throw std::runtime_error("잘못된 메시지 세그먼트 수");
        const auto n = header[0] + 1;
        const auto headerWords = (n + 2) / 2;
        size_t rest = headerWords * 8 - 4;
        if (input.read(header + 1, rest) != rest) return truncated();
        uint64_t count = headerWords;
        for (unsigned i = 1; i <= n; ++i) count += header[i];
        if (count > 16 * 1024 * 1024 || !header[1]) throw std::runtime_error("잘못된 메시지 길이");
        words.resize(count);
        memcpy(words.data(), header, headerWords * 8);
        size_t bytes = (count - headerWords) * 8;
        if (input.read(words.data() + headerWords, bytes) != bytes) return truncated();
        capnp::FlatArrayMessageReader message(kj::arrayPtr(reinterpret_cast<const capnp::word *>(words.data()), count));
        auto event = message.getRoot<Event>();
        ++bounds.count;
        auto t = static_cast<int64_t>(event.getLogMonoTime());
        if (t <= 0) { ++bounds.invalid; return true; }
        if (previous && t < previous) ++bounds.regressions;
        previous = t;
        // loggerd repeats the route's original initData (including its old
        // logMonoTime) in every segment. It describes the route, not coverage.
        if (event.which() != Event::INIT_DATA) {
            if (!bounds.start || t < bounds.start) bounds.start = t;
            bounds.end = std::max(bounds.end, t);
        }
        // Feed invalid observations as barriers too. A short loss of fix
        // cannot be inferred from the spacing of the valid fixes alone.
        if (sink.position && (event.isGpsLocation() || event.isGpsLocationExternal())) {
            const bool external = event.isGpsLocationExternal();
            auto gps = external ? event.getGpsLocationExternal() : event.getGpsLocation();
            const bool valid = event.getValid() && gps.getHasFix();
            sink.position(sink.context, t, external ? 1 : 0,
                          valid ? gps.getLatitude() : NAN, valid ? gps.getLongitude() : NAN);
        } else if (sink.position && event.isLiveLocationKalmanDEPRECATED()) {
            auto fix = event.getLiveLocationKalmanDEPRECATED();
            auto position = fix.getPositionGeodetic();
            auto values = position.getValue();
            const bool valid = event.getValid() && fix.getGpsOK() && fix.getInputsOK() &&
                fix.getStatus() == cereal::LiveLocationKalman::Status::VALID &&
                position.getValid() && values.size() >= 2;
            sink.position(sink.context, t, 2, valid ? values[0] : NAN, valid ? values[1] : NAN);
        }
        if (sink.travel && event.isDeviceMotion()) {
            auto motion = event.getDeviceMotion();
            auto r = motion.getOrientationNED(), v = motion.getVelocityDevice();
            // Both measurements use the device frame, so the installation
            // cancels. The filter's yaw reference need not be geographic north.
            // Integrate this velocity only in a local coordinate system.
            double east = NAN, north = NAN;
            if (event.getValid() && motion.getInputsOK() && motion.getSensorsOK() &&
                motion.getPosenetOK() && r.getValid() && v.getValid() &&
                std::abs(r.getX()) <= 3.15 && std::abs(r.getY()) <= 1.58 && std::abs(r.getZ()) <= 3.15 &&
                std::isfinite(r.getZStd()) && r.getZStd() >= 0 &&
                v.getXStd() >= 0 && v.getXStd() <= 2 && v.getYStd() >= 0 && v.getYStd() <= 2) {
                const double a = std::cos(r.getX()), b = std::sin(r.getX());
                const double c = std::cos(r.getY()), d = std::sin(r.getY());
                const double e = std::cos(r.getZ()), f = std::sin(r.getZ());
                const double forward = c*v.getX() + d*(b*v.getY() + a*v.getZ());
                const double right = a*v.getY() - b*v.getZ();
                north = e*forward - f*right;
                east = f*forward + e*right;
            }
            const uint64_t stamp = motion.getTimestamp();
            // Older recordings leave timestamp unset. In that case use
            // logMonoTime. An explicitly stale or future measurement is
            // a break, never a fresh velocity at publication time.
            if (stamp && (stamp > uint64_t(t) || uint64_t(t)-stamp > 250000000)) {
                sink.travel(sink.context, t, NAN, NAN);
            } else {
                sink.travel(sink.context, stamp ? int64_t(stamp) : t, east, north);
            }
        }
        if (event.getValid()) handle(event, t);
        // A calibration lost or rejected by the device must invalidate the
        // previous ground transform, even though normal invalid events are skipped.
        else if (sink.calibration && event.which() == Event::EXTRINSICS_CALIBRATION)
            sink.calibration(sink.context, t, NaruCalibration{});
        else if (sink.radar && (event.which() == Event::RADAR_STATE || event.which() == Event::RADAR_TRACKS))
            sink.radar(sink.context, t, 0, event.which() == Event::RADAR_STATE, nullptr, 0);
        else if (sink.model && event.which() == Event::MODEL_V2)
            sink.model(sink.context, t, -1, -1);
        else if (sink.motion && event.which() == Event::CAR_STATE)
            sink.motion(sink.context, t, NAN, NAN, 0);
        else if (sink.spin && event.which() == Event::DEVICE_MOTION)
            sink.spin(sink.context, t, NAN, NAN, NAN);
        else if (sink.status && event.which() == Event::SELFDRIVE_STATE)
            sink.status(sink.context, t, -1, 0);
        else if (sink.torque && event.which() == Event::CAR_OUTPUT)
            sink.torque(sink.context, t, NAN);
        else if (sink.planning && event.which() == Event::LONGITUDINAL_PLAN)
            sink.planning(sink.context, t, -1);
        return true;
    }

    void handle(Event::Reader event, int64_t t) {
        auto ctx = sink.context;
        auto camera = [&](int stream, cereal::EncodeIndex::Reader idx) {
            if (!sink.frame || idx.getSegmentNum() < 0) return;
            sink.frame(ctx, stream, idx.getSegmentNum(), idx.getSegmentId(), idx.getFrameId(), t,
                       int64_t(idx.getTimestampSof()), int64_t(idx.getTimestampEof()));
        };
        switch (event.which()) {
            case Event::NARROW_ROAD_ENCODE_IDX: camera(0, event.getNarrowRoadEncodeIdx()); break;
            case Event::WIDE_ROAD_ENCODE_IDX: camera(1, event.getWideRoadEncodeIdx()); break;
            case Event::CABIN_ENCODE_IDX: camera(2, event.getCabinEncodeIdx()); break;
            case Event::Q_NARROW_ROAD_ENCODE_IDX: camera(3, event.getQNarrowRoadEncodeIdx()); break;
            case Event::INIT_DATA: {
                if (!sink.meta) break;
                auto info = event.getInitData();
                if (info.getWallTimeNanos() > 0) {
                    sink.meta(ctx, "initWallTimeNS", std::to_string(info.getWallTimeNanos()).c_str());
                    sink.meta(ctx, "initMonoTimeNS", std::to_string(t).c_str());
                }
                if (sink.model) {
                    auto params = info.getParams().getEntries();
                    for (unsigned i = 0; i < std::min(params.size(), 4096u); ++i) {
                        if (params[i].getKey() != "AlphaLongitudinalEnabled") continue;
                        auto value = params[i].getValue();
                        if (value.size() == 1 && (value[0] == '0' || value[0] == '1'))
                            sink.meta(ctx, "alphaLong", value[0] == '1' ? "1" : "0");
                        break;
                    }
                }
                sink.meta(ctx, "version", info.getVersion().cStr());
                sink.meta(ctx, "gitCommit", info.getGitCommit().cStr());
                sink.meta(ctx, "gitBranch", info.getGitBranch().cStr());
                KJ_IF_MAYBE(device, capnp::DynamicEnum(info.getDeviceType()).getEnumerant()) {
                    sink.meta(ctx, "deviceType", device->getProto().getName().cStr());
                }
                break;
            }
            case Event::CAR_PARAMS: {
                auto params = event.getCarParams();
                if (sink.meta) sink.meta(ctx, "carFingerprint", params.getCarFingerprint().cStr());
                if (sink.meta && sink.model)
                    sink.meta(ctx, "longitudinal", params.getAlphaLongitudinalAvailable() ? "alpha" :
                              (params.getOpenpilotLongitudinalControl() ? "1" : "0"));
                break;
            }
            case Event::CAR_STATE: {
                if (!sink.motion) break;
                auto car = event.getCarState();
                if (car.getCanValid())
                    sink.motion(ctx, t, car.getVEgo(), car.getAEgo(), car.getBrakePressed());
                else sink.motion(ctx, t, NAN, NAN, 0);
                break;
            }
            case Event::DEVICE_MOTION: {
                if (!sink.spin) break;
                auto motion = event.getDeviceMotion();
                auto rate = motion.getAngularVelocityDevice();
                if (motion.getInputsOK() && motion.getSensorsOK() && rate.getValid() &&
                    rate.getZStd() >= 0 && rate.getZStd() <= 0.05f) {
                    sink.spin(ctx, t, rate.getX(), rate.getY(), rate.getZ());
                } else sink.spin(ctx, t, NAN, NAN, NAN);
                break;
            }
            case Event::CAR_OUTPUT:
                if (sink.torque) {
                    auto output = event.getCarOutput();
                    sink.torque(ctx, t, output.hasActuatorsOutput() ? output.getActuatorsOutput().getTorque() : NAN);
                }
                break;
            case Event::SELFDRIVE_STATE: {
                if (!sink.status) break;
                auto ss = event.getSelfdriveState();
                using State = cereal::SelfdriveState::OpenpilotState;
                bool override = ss.getState() == State::PRE_ENABLED || ss.getState() == State::OVERRIDING;
                sink.status(ctx, t, override ? 2 : ss.getEnabled() ? 1 : 0, ss.getEnabled() || ss.getEngageable());
                break;
            }
            case Event::LONGITUDINAL_PLAN:
                if (sink.planning) sink.planning(ctx, t, event.getLongitudinalPlan().getLongitudinalPlanSource() ==
                    cereal::LongitudinalPlan::LongitudinalPlanSource::E2E);
                break;
            case Event::CAN:
            case Event::SENDCAN: {
                if (!sink.packet) break;
                bool sent = event.which() == Event::SENDCAN;
                auto packets = sent ? event.getSendcan() : event.getCan();
                if (packets.size() > 65536) throw std::runtime_error("CAN 목록 크기 초과");
                for (auto packet : packets) {
                    auto data = packet.getDat();
                    if (data.size() <= 64)
                        sink.packet(ctx, t, sent, packet.getSrc(), packet.getAddress(), data.begin(), data.size());
                }
                break;
            }
            case Event::NARROW_ROAD_CAMERA_STATE:
            case Event::WIDE_ROAD_CAMERA_STATE: {
                if (!sink.calibration || !sink.meta) break;
                const bool wide = event.which() == Event::WIDE_ROAD_CAMERA_STATE;
                auto state = wide ? event.getWideRoadCameraState() : event.getNarrowRoadCameraState();
                int sensor = int(state.getSensor());
                // A transformed raster needs its own intrinsics. Full dimensions
                // alone cannot prove the optical centre or the field of view.
                const auto transform = state.getTransform();
                if (transform.size()) {
                    bool identity = transform.size() == 9;
                    for (unsigned i=0; identity && i<9; ++i) {
                        identity = std::abs(transform[i] - (i % 4 == 0 ? 1.0f : 0.0f)) < 1e-6f;
                    }
                    if (!identity) sensor = -2;
                }
                // The sensor is a property of the stream. Do not silently guess
                // a single lens if the recorded source changes within a segment.
                auto& knownSensor = sensors[wide];
                if (knownSensor == sensor || knownSensor == -2) break;
                knownSensor = knownSensor == -1 ? sensor : -2;
                sink.meta(ctx, wide ? "wideSensor" : "roadSensor", std::to_string(knownSensor).c_str());
                break;
            }
            case Event::EXTRINSICS_CALIBRATION: {
                if (!sink.calibration) break;
                auto data = event.getExtrinsicsCalibration();
                auto r = data.getRpyCalib(), w = data.getWideFromDeviceEuler(), h = data.getHeight();
                NaruCalibration c{};
                if (data.getCalStatus() == cereal::ExtrinsicsCalibration::Status::CALIBRATED &&
                    r.size() == 3 && h.size() >= 1) {
                    c.roll = r[0]; c.pitch = r[1]; c.yaw = r[2]; c.height = h[0]; c.valid = 1;
                    if (w.size() == 3) {
                        c.wideRoll = w[0]; c.widePitch = w[1]; c.wideYaw = w[2]; c.hasWide = 1;
                    }
                }
                sink.calibration(ctx, t, c);
                break;
            }
            case Event::RADAR_STATE: {
                if (!sink.radar) break;
                auto state = event.getRadarState();
                NaruTarget targets[2];
                size_t n = 0;
                auto append = [&](int slot, cereal::RadarState::LeadData::Reader data) {
                    if (!data.getPresent()) return;
                    const int id = data.getRadarTrackId();
                    targets[n++] = {uint64_t(std::max(0, id)), data.getDRel(), data.getYRel(),
                                    data.getVRel(), data.getVLeadK(), data.getALeadK(), slot, data.getRadar() && id >= 0};
                };
                append(1, state.getLeadOne());
                append(2, state.getLeadTwo());
                sink.radar(ctx, t, int64_t(state.getMdMonoTime()), 1, targets, n);
                break;
            }
            case Event::RADAR_TRACKS: {
                if (!sink.radar) break;
                const auto data = event.getRadarTracks();
                auto errors = data.getErrors();
                if (errors.getRadarFault() || errors.getCanError() || errors.getWrongConfig() ||
                    errors.getRadarUnavailableTemporary()) { sink.radar(ctx,t,0,0,nullptr,0); break; }
                const auto tracks = data.getPoints();
                // Never interpret raw radar returns as classified vehicles.
                if (tracks.size() > 2048) { sink.radar(ctx,t,0,0,nullptr,0); break; }
                std::vector<NaruTarget> points;
                points.reserve(tracks.size());
                for (auto track : tracks) {
                    points.push_back({track.getTrackId(), track.getDRel(), track.getYRel(), track.getVRel(), NAN, NAN, 0, 1});
                }
                sink.radar(ctx,t,0,0,points.data(),points.size());
                break;
            }
            case Event::MODEL_V2: {
                if (!sink.model || !sink.line) break;
                auto model = event.getModelV2();
                sink.model(ctx, t, model.getFrameId(), model.getFrameIdExtra());
                if (sink.profile) {
                    auto profile = [&](int field, auto array, unsigned limit) {
                        float values[128];
                        unsigned n = std::min(limit, array.size());
                        for (unsigned i = 0; i < n; ++i) values[i] = array[i];
                        if (n) sink.profile(ctx, field, values, n);
                    };
                    profile(0, model.getLaneLineProbs(), 8);
                    profile(1, model.getRoadEdgeStds(), 8);
                    profile(2, model.getAcceleration().getX(), 128);
                    profile(3, model.getVelocity().getX(), 128);
                }
                if (sink.lead) {
                    auto leads = model.getLeadsV3();
                    for (unsigned index=0; index < std::min(leads.size(), 64u); ++index) {
                        auto lead = leads[index];
                        auto x = lead.getX(), y = lead.getY(), times = lead.getT(), accels = lead.getA();
                        auto xStd = lead.getXStd(), yStd = lead.getYStd();
                        NaruLeadPoint path[64];
                        const unsigned count = std::min({x.size(), y.size(), 64u});
                        for (unsigned i=0; i<count; ++i) {
                            path[i] = {x[i], y[i], i<times.size() ? times[i] : NAN, i<accels.size() ? accels[i] : NAN,
                                       i<xStd.size() ? xStd[i] : NAN, i<yStd.size() ? yStd[i] : NAN};
                        }
                        if (count) sink.lead(ctx, int(index), lead.getProb(), lead.getProbTime(), path, count);
                    }
                }
                auto line = [&](int group, int index, cereal::XYZTData::Reader path) {
                    auto x = path.getX(), y = path.getY(), z = path.getZ();
                    float points[128 * 3];
                    size_t size = 0;
                    for (unsigned i = 0; i < std::min({x.size(), y.size(), z.size(), 128u}); ++i) {
                        // Do not reindex downstream acceleration samples across a bad point.
                        if (!std::isfinite(x[i]) || !std::isfinite(y[i]) || !std::isfinite(z[i])) break;
                        points[size++] = x[i]; points[size++] = y[i]; points[size++] = z[i];
                    }
                    if (size) sink.line(ctx, t, group, index, points, size);
                };
                line(0, 0, model.getPosition());
                auto lanes = model.getLaneLines(), edges = model.getRoadEdges();
                for (unsigned i=0; i<std::min(8u, lanes.size()); ++i) line(1, i, lanes[i]);
                for (unsigned i=0; i<std::min(8u, edges.size()); ++i) line(2, i, edges[i]);
                break;
            }
            default: break;
        }
        if (!sink.path && selections.empty()) return;
        auto& service = services[uint16_t(event.which())];
        if (service.seen && service.selected.empty() && (!sink.path || service.seen % 256 != 0)) {
            ++service.seen;
            return;
        }
        capnp::DynamicStruct::Reader root(event);
        KJ_IF_MAYBE(field, root.which()) {
            if (!service.seen) {
                service.name = field->getProto().getName().cStr();
                auto found = selections.find(service.name);
                if (found != selections.end()) service.selected = found->second;
            }
            if (!root.has(*field)) return;
            auto data = root.get(*field);
            if (sink.path && service.seen % 256 == 0) {
                unsigned budget = 4096;
                discover(data, service.name, 0, budget, known, sink);
            }
            ++service.seen;
            if (sink.sample) for (const auto& path : service.selected) path.emit(data, t, sink);
        }
    }
};

NaruLog *naru_open(const char *file, const char *paths, NaruOutput output, char *error, size_t capacity) {
    try { return new NaruLog(file, paths, output); }
    catch (const kj::Exception& e) { copyError(error, capacity, e.getDescription().cStr()); }
    catch (const std::exception& e) { copyError(error, capacity, e.what()); }
    catch (...) { copyError(error, capacity, "로그 스트림을 열지 못했습니다."); }
    return nullptr;
}

int naru_read(NaruLog *reader, uint32_t maximum, NaruBounds *bounds, char *error, size_t capacity) {
    try {
        for (unsigned i = 0; i < maximum; ++i) {
            if (!reader->next()) { *bounds = reader->bounds; return 0; }
        }
        *bounds = reader->bounds;
        return 1;
    } catch (const MissingZstdTail& e) {
        *bounds = reader->bounds;
        bounds->truncated = 1;
        copyError(error, capacity, e.what());
        return NARU_MISSING_ZSTD_TAIL;
    } catch (const kj::Exception& e) { copyError(error, capacity, e.getDescription().cStr()); }
    catch (const std::exception& e) { copyError(error, capacity, e.what()); }
    catch (...) { copyError(error, capacity, "로그를 읽지 못했습니다."); }
    return -1;
}

void naru_close(NaruLog *reader) { delete reader; }
