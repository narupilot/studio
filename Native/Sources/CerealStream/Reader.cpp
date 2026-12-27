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
        if (event.getValid()) handle(event, t);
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
            case Event::GPS_LOCATION:
            case Event::GPS_LOCATION_EXTERNAL: {
                auto gps = event.which() == Event::GPS_LOCATION ? event.getGpsLocation() : event.getGpsLocationExternal();
                if (sink.position && gps.getHasFix() && std::abs(gps.getLatitude()) <= 90 && std::abs(gps.getLongitude()) <= 180)
                    sink.position(ctx, t, gps.getLatitude(), gps.getLongitude());
                break;
            }
            case Event::INIT_DATA: {
                if (!sink.meta) break;
                auto info = event.getInitData();
                if (info.getWallTimeNanos() > 0) {
                    sink.meta(ctx, "initWallTimeNS", std::to_string(info.getWallTimeNanos()).c_str());
                    sink.meta(ctx, "initMonoTimeNS", std::to_string(t).c_str());
                }
                sink.meta(ctx, "version", info.getVersion().cStr());
                sink.meta(ctx, "gitCommit", info.getGitCommit().cStr());
                sink.meta(ctx, "gitBranch", info.getGitBranch().cStr());
                KJ_IF_MAYBE(device, capnp::DynamicEnum(info.getDeviceType()).getEnumerant()) {
                    sink.meta(ctx, "deviceType", device->getProto().getName().cStr());
                }
                break;
            }
            case Event::CAR_PARAMS:
                if (sink.meta) sink.meta(ctx, "carFingerprint", event.getCarParams().getCarFingerprint().cStr());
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
            case Event::MODEL_V2: {
                if (!sink.line) break;
                auto model = event.getModelV2();
                auto line = [&](int group, int index, cereal::XYZTData::Reader path) {
                    auto x = path.getX(), y = path.getY(), z = path.getZ();
                    float points[128 * 3];
                    size_t size = 0;
                    for (unsigned i = 0; i < std::min({x.size(), y.size(), z.size(), 128u}); ++i) {
                        if (!std::isfinite(x[i]) || !std::isfinite(y[i]) || !std::isfinite(z[i])) continue;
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
    } catch (const kj::Exception& e) { copyError(error, capacity, e.getDescription().cStr()); }
    catch (const std::exception& e) { copyError(error, capacity, e.what()); }
    catch (...) { copyError(error, capacity, "로그를 읽지 못했습니다."); }
    return -1;
}

void naru_close(NaruLog *reader) { delete reader; }
