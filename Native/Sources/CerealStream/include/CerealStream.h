#pragma once
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// All buffers are borrowed for the duration of a synchronous callback.
// Readers are independent, confined to one producer and have no UI dependencies.
typedef struct NaruLog NaruLog;
typedef struct {
    float x, y, time, acceleration, xStd, yStd;
} NaruLeadPoint;
typedef struct {
    uint64_t track;
    float distance, left, speed, velocity, acceleration;
    int slot, tracked;
} NaruTarget;
typedef struct {
    float roll, pitch, yaw, height, wideRoll, widePitch, wideYaw;
    int valid, hasWide;
} NaruCalibration;
typedef struct {
    void *context;
    void (*meta)(void *, const char *, const char *);
    void (*frame)(void *, int, int32_t, uint32_t, uint32_t, int64_t, int64_t, int64_t);
    // Position source 0 = internal, 1 = external, 2 = geodetic filter.
    // A non-finite value is an explicit break, never a fix at zero.
    void (*position)(void *, int64_t, int, double, double);
    void (*travel)(void *, int64_t, double, double);
    void (*path)(void *, const char *);
    void (*sample)(void *, const char *, int64_t, double);
    void (*packet)(void *, int64_t, int, uint8_t, uint32_t, const uint8_t *, size_t);
    void (*model)(void *, int64_t, int64_t, int64_t);
    void (*profile)(void *, int, const float *, size_t);
    void (*motion)(void *, int64_t, float, float, int);
    void (*spin)(void *, int64_t, float, float, float);
    void (*torque)(void *, int64_t, float);
    void (*status)(void *, int64_t, int, int);
    void (*planning)(void *, int64_t, int);
    void (*lead)(void *, int, float, float, const NaruLeadPoint *, size_t);
    void (*radar)(void *, int64_t, int64_t, int, const NaruTarget *, size_t);
    void (*calibration)(void *, int64_t, NaruCalibration);
    void (*line)(void *, int64_t, int, int, const float *, size_t);
} NaruOutput;

typedef struct {
    int64_t start, end;
    uint64_t count, regressions, invalid;
    int truncated;
} NaruBounds;

NaruLog *naru_open(const char *file, const char *paths, NaruOutput output, char *error, size_t capacity);
// 1 for more input, 0 at EOF, -1 for a terminal error. A missing Zstd
// tail is also terminal. Only complete prior messages have been emitted.
enum { NARU_MISSING_ZSTD_TAIL = -2 };
int naru_read(NaruLog *reader, uint32_t maxEvents, NaruBounds *bounds, char *error, size_t capacity);
void naru_close(NaruLog *reader);

#ifdef __cplusplus
}
#endif
