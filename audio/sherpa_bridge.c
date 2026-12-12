#include "sherpa_bridge.h"
#include "sherpa_offline_abi.h"

#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef const char *(*FnGetVersionStr)(void);
typedef const SherpaOnnxOfflineRecognizer *(*FnCreateOfflineRecognizer)(
    const SherpaOnnxOfflineRecognizerConfig *config);
typedef void (*FnDestroyOfflineRecognizer)(
    const SherpaOnnxOfflineRecognizer *recognizer);
typedef const SherpaOnnxOfflineStream *(*FnCreateOfflineStream)(
    const SherpaOnnxOfflineRecognizer *recognizer);
typedef void (*FnDestroyOfflineStream)(
    const SherpaOnnxOfflineStream *stream);
typedef void (*FnAcceptWaveformOffline)(
    const SherpaOnnxOfflineStream *stream,
    int32_t sample_rate,
    const float *samples,
    int32_t n);
typedef void (*FnDecodeOfflineStream)(
    const SherpaOnnxOfflineRecognizer *recognizer,
    const SherpaOnnxOfflineStream *stream);
typedef const SherpaOnnxOfflineRecognizerResult *(*FnGetOfflineStreamResult)(
    const SherpaOnnxOfflineStream *stream);
typedef void (*FnDestroyOfflineRecognizerResult)(
    const SherpaOnnxOfflineRecognizerResult *r);

struct AgySherpaContext {
    void *ort_handle;
    void *capi_handle;
    const SherpaOnnxOfflineRecognizer *recognizer;

    FnGetVersionStr fn_version;
    FnCreateOfflineRecognizer fn_create_recognizer;
    FnDestroyOfflineRecognizer fn_destroy_recognizer;
    FnCreateOfflineStream fn_create_stream;
    FnDestroyOfflineStream fn_destroy_stream;
    FnAcceptWaveformOffline fn_accept_waveform;
    FnDecodeOfflineStream fn_decode_stream;
    FnGetOfflineStreamResult fn_get_result;
    FnDestroyOfflineRecognizerResult fn_destroy_result;

    float *scratch;
    int32_t scratch_cap;
    char version_str[64];
};

static void set_err(char *err_buf, int err_buf_len, const char *msg) {
    if (err_buf && err_buf_len > 0) {
        snprintf(err_buf, (size_t)err_buf_len, "%s", msg ? msg : "unknown error");
    }
}

static char *dup_or_empty(const char *s) {
    if (!s) {
        char *empty = (char *)malloc(1);
        if (empty) empty[0] = '\0';
        return empty;
    }
    return strdup(s);
}

AgySherpaContext *agy_sherpa_create(
    const char *lib_dir,
    int backend,
    const char *model_path,
    const char *tokens_path,
    int num_threads,
    char *err_buf,
    int err_buf_len
) {
    if (!lib_dir || !model_path || !tokens_path) {
        set_err(err_buf, err_buf_len, "invalid null argument");
        return NULL;
    }

    AgySherpaContext *ctx = (AgySherpaContext *)calloc(1, sizeof(AgySherpaContext));
    if (!ctx) {
        set_err(err_buf, err_buf_len, "out of memory");
        return NULL;
    }

    char ort_path[1024];
    char capi_path[1024];
    snprintf(ort_path, sizeof(ort_path), "%s/libonnxruntime.dylib", lib_dir);
    snprintf(capi_path, sizeof(capi_path), "%s/libsherpa-onnx-c-api.dylib", lib_dir);

    ctx->ort_handle = dlopen(ort_path, RTLD_NOW | RTLD_GLOBAL);
    if (!ctx->ort_handle) {
        char msg[1280];
        snprintf(msg, sizeof(msg), "dlopen(%s) failed: %s", ort_path, dlerror());
        set_err(err_buf, err_buf_len, msg);
        agy_sherpa_destroy(ctx);
        return NULL;
    }

    ctx->capi_handle = dlopen(capi_path, RTLD_NOW | RTLD_LOCAL);
    if (!ctx->capi_handle) {
        char msg[1280];
        snprintf(msg, sizeof(msg), "dlopen(%s) failed: %s", capi_path, dlerror());
        set_err(err_buf, err_buf_len, msg);
        agy_sherpa_destroy(ctx);
        return NULL;
    }

    ctx->fn_version = (FnGetVersionStr)dlsym(ctx->capi_handle, "SherpaOnnxGetVersionStr");
    ctx->fn_create_recognizer = (FnCreateOfflineRecognizer)dlsym(ctx->capi_handle, "SherpaOnnxCreateOfflineRecognizer");
    ctx->fn_destroy_recognizer = (FnDestroyOfflineRecognizer)dlsym(ctx->capi_handle, "SherpaOnnxDestroyOfflineRecognizer");
    ctx->fn_create_stream = (FnCreateOfflineStream)dlsym(ctx->capi_handle, "SherpaOnnxCreateOfflineStream");
    ctx->fn_destroy_stream = (FnDestroyOfflineStream)dlsym(ctx->capi_handle, "SherpaOnnxDestroyOfflineStream");
    ctx->fn_accept_waveform = (FnAcceptWaveformOffline)dlsym(ctx->capi_handle, "SherpaOnnxAcceptWaveformOffline");
    ctx->fn_decode_stream = (FnDecodeOfflineStream)dlsym(ctx->capi_handle, "SherpaOnnxDecodeOfflineStream");
    ctx->fn_get_result = (FnGetOfflineStreamResult)dlsym(ctx->capi_handle, "SherpaOnnxGetOfflineStreamResult");
    ctx->fn_destroy_result = (FnDestroyOfflineRecognizerResult)dlsym(ctx->capi_handle, "SherpaOnnxDestroyOfflineRecognizerResult");

    if (!ctx->fn_create_recognizer || !ctx->fn_destroy_recognizer ||
        !ctx->fn_create_stream || !ctx->fn_destroy_stream ||
        !ctx->fn_accept_waveform || !ctx->fn_decode_stream ||
        !ctx->fn_get_result || !ctx->fn_destroy_result) {
        set_err(err_buf, err_buf_len, "missing required SherpaOnnx offline C API symbols");
        agy_sherpa_destroy(ctx);
        return NULL;
    }

    if (ctx->fn_version) {
        const char *ver = ctx->fn_version();
        snprintf(ctx->version_str, sizeof(ctx->version_str), "%s", ver ? ver : "unknown");
    } else {
        snprintf(ctx->version_str, sizeof(ctx->version_str), "unknown");
    }

    // Over-allocate zeroed storage for forward compatibility with trailing struct fields
    size_t cfg_bytes = sizeof(SherpaOnnxOfflineRecognizerConfig) + 512;
    SherpaOnnxOfflineRecognizerConfig *cfg = (SherpaOnnxOfflineRecognizerConfig *)calloc(1, cfg_bytes);
    if (!cfg) {
        set_err(err_buf, err_buf_len, "out of memory allocating recognizer config");
        agy_sherpa_destroy(ctx);
        return NULL;
    }

    cfg->feat_config.sample_rate = 16000;
    cfg->feat_config.feature_dim = 80;
    cfg->model_config.tokens = tokens_path;
    cfg->model_config.num_threads = num_threads > 0 ? num_threads : 2;
    cfg->model_config.debug = 0;
    cfg->model_config.provider = "cpu";
    cfg->decoding_method = "greedy_search";
    cfg->max_active_paths = 4;

    if (backend == 1) {
        cfg->model_config.sense_voice.model = model_path;
        cfg->model_config.sense_voice.language = "auto";
        cfg->model_config.sense_voice.use_itn = 1;
    } else if (backend == 2) {
        cfg->model_config.paraformer.model = model_path;
    } else {
        free(cfg);
        set_err(err_buf, err_buf_len, "unsupported backend code");
        agy_sherpa_destroy(ctx);
        return NULL;
    }

    ctx->recognizer = ctx->fn_create_recognizer(cfg);
    free(cfg);

    if (!ctx->recognizer) {
        set_err(err_buf, err_buf_len, "SherpaOnnxCreateOfflineRecognizer returned NULL");
        agy_sherpa_destroy(ctx);
        return NULL;
    }

    return ctx;
}

void agy_sherpa_destroy(AgySherpaContext *ctx) {
    if (!ctx) return;
    if (ctx->recognizer && ctx->fn_destroy_recognizer) {
        ctx->fn_destroy_recognizer(ctx->recognizer);
        ctx->recognizer = NULL;
    }
    if (ctx->scratch) {
        free(ctx->scratch);
        ctx->scratch = NULL;
        ctx->scratch_cap = 0;
    }
    if (ctx->capi_handle) {
        dlclose(ctx->capi_handle);
        ctx->capi_handle = NULL;
    }
    if (ctx->ort_handle) {
        dlclose(ctx->ort_handle);
        ctx->ort_handle = NULL;
    }
    free(ctx);
}

const char *agy_sherpa_version(AgySherpaContext *ctx) {
    if (!ctx) return "";
    return ctx->version_str;
}

int agy_sherpa_decode_int16(
    AgySherpaContext *ctx,
    const int16_t *samples,
    int32_t sample_count,
    int32_t sample_rate,
    AgySherpaDecodeResult *out_result
) {
    if (!ctx || !ctx->recognizer || !samples || sample_count <= 0 || !out_result) {
        return -1;
    }
    memset(out_result, 0, sizeof(*out_result));

    if (sample_count > ctx->scratch_cap) {
        float *next = (float *)realloc(ctx->scratch, (size_t)sample_count * sizeof(float));
        if (!next) return -2;
        ctx->scratch = next;
        ctx->scratch_cap = sample_count;
    }

    const float scale = 1.0f / 32768.0f;
    for (int32_t i = 0; i < sample_count; i++) {
        ctx->scratch[i] = (float)samples[i] * scale;
    }

    const SherpaOnnxOfflineStream *stream = ctx->fn_create_stream(ctx->recognizer);
    if (!stream) return -3;

    ctx->fn_accept_waveform(stream, sample_rate > 0 ? sample_rate : 16000, ctx->scratch, sample_count);
    ctx->fn_decode_stream(ctx->recognizer, stream);
    const SherpaOnnxOfflineRecognizerResult *res = ctx->fn_get_result(stream);
    if (!res) {
        ctx->fn_destroy_stream(stream);
        return -4;
    }

    out_result->text = dup_or_empty(res->text);
    out_result->lang = dup_or_empty(res->lang);
    out_result->emotion = dup_or_empty(res->emotion);
    out_result->event = dup_or_empty(res->event);

    ctx->fn_destroy_result(res);
    ctx->fn_destroy_stream(stream);
    return 0;
}

void agy_sherpa_free_result(AgySherpaDecodeResult *res) {
    if (!res) return;
    free(res->text);
    free(res->lang);
    free(res->emotion);
    free(res->event);
    res->text = NULL;
    res->lang = NULL;
    res->emotion = NULL;
    res->event = NULL;
}
