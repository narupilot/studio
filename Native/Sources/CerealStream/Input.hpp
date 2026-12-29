#pragma once
#include <bzlib.h>
#include <zstd.h>
#include <array>
#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <memory>
#include <stdexcept>
#include <string>

// A clean EOF in the middle of an otherwise decodable Zstd frame is
// different from a bad block, failed checksum or filesystem read error.
struct MissingZstdTail final : std::runtime_error {
    MissingZstdTail(): std::runtime_error("Zstandard 스트림이 잘렸습니다.") {}
};

// Only one compressed and one expanded chunk are retained, independent of file size.
class Input {
    enum { capacity = 128 * 1024 };
    std::unique_ptr<FILE, decltype(&fclose)> file{nullptr, fclose};
    std::unique_ptr<ZSTD_DStream, decltype(&ZSTD_freeDStream)> zstd{nullptr, ZSTD_freeDStream};
    BZFILE *bzip = nullptr;
    std::array<uint8_t, capacity> compressed, expanded;
    ZSTD_inBuffer input{compressed.data(), 0, 0};
    bool finished = false;
    size_t need = 1, position = 0, limit = 0;

    size_t raw(void *dst, size_t length) {
        size_t count = fread(dst, 1, length, file.get());
        if (ferror(file.get())) throw std::runtime_error("원본을 읽을 수 없습니다.");
        return count;
    }
    size_t fill() {
        if (finished) return 0;
        while (bzip) {
            int state;
            int n = BZ2_bzRead(&state, bzip, expanded.data(), capacity);
            if (state == BZ_STREAM_END) {
                // Preserve bytes read past this member, even at an exact block boundary.
                void* rest = nullptr;
                int count = 0;
                BZ2_bzReadGetUnused(&state, bzip, &rest, &count);
                if (state != BZ_OK || count < 0 || count > BZ_MAX_UNUSED) throw std::runtime_error("잘못된 BZip2 경계");
                if (count) std::memcpy(compressed.data(), rest, size_t(count));
                BZ2_bzReadClose(&state, bzip);
                bzip = nullptr;
                if (!count) count = int(raw(compressed.data(), BZ_MAX_UNUSED));
                if (!count) { finished = true; return size_t(n); }
                bzip = BZ2_bzReadOpen(&state, file.get(), 0, 0, compressed.data(), count);
                if (!bzip || state != BZ_OK) throw std::runtime_error("BZip2 초기화 실패");
            } else if (state != BZ_OK) throw std::runtime_error("BZip2 스트림이 손상되었습니다.");
            if (n > 0) return size_t(n);
        }
        if (!zstd) return raw(expanded.data(), capacity);
        ZSTD_outBuffer output{expanded.data(), capacity, 0};
        while (!output.pos) {
            if (input.pos == input.size) {
                input.size = raw(compressed.data(), capacity);
                input.pos = 0;
            }
            if (!input.size && !need) return 0;
            need = ZSTD_decompressStream(zstd.get(), &output, &input);
            if (ZSTD_isError(need)) throw std::runtime_error(ZSTD_getErrorName(need));
            if (!input.size && !output.pos && need) throw MissingZstdTail();
        }
        return output.pos;
    }
public:
    explicit Input(const std::string& name): file(fopen(name.c_str(), "rb"), fclose) {
        if (!file) throw std::runtime_error("원본 로그에 접근할 수 없습니다.");
        uint8_t header[4]{};
        if (raw(header, 4) != 4 || fseek(file.get(), 0, SEEK_SET)) throw std::runtime_error("로그 헤더가 없습니다.");
        if (memcmp(header, "\x28\xb5\x2f\xfd", 4) == 0) {
            zstd.reset(ZSTD_createDStream());
            if (!zstd || ZSTD_isError(ZSTD_DCtx_setParameter(zstd.get(), ZSTD_d_windowLogMax, 27))) {
                throw std::runtime_error("Zstandard 초기화 실패");
            }
        } else if (memcmp(header, "BZh", 3) == 0) {
            int state;
            bzip = BZ2_bzReadOpen(&state, file.get(), 0, 0, nullptr, 0);
            if (!bzip || state != BZ_OK) throw std::runtime_error("BZip2 초기화 실패");
        } else if (name.ends_with(".zst") || name.ends_with(".bz2")) {
            throw std::runtime_error("압축 형식이 파일과 일치하지 않습니다.");
        }
    }
    ~Input() {
        if (bzip) { int state; BZ2_bzReadClose(&state, bzip); }
    }
    size_t read(void *target, size_t size) {
        size_t copied = 0;
        while (copied < size) {
            if (position == limit) {
                position = 0;
                limit = fill();
                if (!limit) break;
            }
            auto amount = std::min(size - copied, limit - position);
            memcpy(static_cast<uint8_t *>(target) + copied, expanded.data() + position, amount);
            copied += amount;
            position += amount;
        }
        return copied;
    }
};
