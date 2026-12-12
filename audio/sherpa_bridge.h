#ifndef AGY_SHERPA_BRIDGE_H
#define AGY_SHERPA_BRIDGE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct AgySherpaContext AgySherpaContext;

typedef struct AgySherpaDecodeResult {
    char *text;
    char *lang;
    char *emotion;
    char *event;
} AgySherpaDecodeResult;

// backend: 1 = sensevoice, 2 = paraformer
// lib_dir: directory containing libonnxruntime.dylib and libsherpa-onnx-c-api.dylib
AgySherpaContext *agy_sherpa_create(
    const char *lib_dir,
    int backend,
    const char *model_path,
    const char *tokens_path,
    int num_threads,
    char *err_buf,
    int err_buf_len
);

void agy_sherpa_destroy(AgySherpaContext *ctx);

const char *agy_sherpa_version(AgySherpaContext *ctx);

// Decodes mono Int16 PCM directly in memory (zero temporary WAV files).
// Returns 0 on success, non-zero on failure. Free fields via agy_sherpa_free_result().
int agy_sherpa_decode_int16(
    AgySherpaContext *ctx,
    const int16_t *samples,
    int32_t sample_count,
    int32_t sample_rate,
    AgySherpaDecodeResult *out_result
);

void agy_sherpa_free_result(AgySherpaDecodeResult *res);

#ifdef __cplusplus
}
#endif

#endif  // AGY_SHERPA_BRIDGE_H
