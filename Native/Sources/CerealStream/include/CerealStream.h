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
    void *context;
    void (*meta)(void *, const char *, const char *);
    void (*frame)(void *, int, int32_t, uint32_t, uint32_t, int64_t, int64_t, int64_t);
    void (*position)(void *, int64_t, double, double);
    void (*path)(void *, const char *);
    void (*sample)(void *, const char *, int64_t, double);
    void (*packet)(void *, int64_t, int, uint8_t, uint32_t, const uint8_t *, size_t);
    void (*line)(void *, int64_t, int, int, const float *, size_t);
} NaruOutput;

typedef struct {
    int64_t start, end;
    uint64_t count, regressions, invalid;
    int truncated;
} NaruBounds;

NaruLog *naru_open(const char *file, const char *paths, NaruOutput output, char *error, size_t capacity);
// 1 for more input, 0 at EOF, -1 for a terminal error.
int naru_read(NaruLog *reader, uint32_t maxEvents, NaruBounds *bounds, char *error, size_t capacity);
void naru_close(NaruLog *reader);

#ifdef __cplusplus
}
#endif
