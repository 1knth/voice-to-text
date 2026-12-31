#include "WhisperCapture.h"
#include <dlfcn.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>

struct parakeet_context;

struct parakeet_context_params {
    bool use_gpu;
    int gpu_device;
};

struct parakeet_full_params {
    int strategy;
    int n_threads;
    int offset_ms;
    int duration_ms;
    bool no_context;
    int audio_ctx;
    void *c1;
    void *u1;
    void *c2;
    void *u2;
    void *c3;
    void *u3;
    void *c4;
    void *u4;
    bool (*abort_callback)(void *user_data);
    void *abort_callback_user_data;
};

typedef void (*ggml_log_cb)(int level, const char *text, void *user_data);
typedef void (*ggml_log_set_fn)(ggml_log_cb cb, void *user_data);
typedef void (*ggml_load_backends_fn)(const char *dir);

typedef struct parakeet_context_params (*pk_default_ctx_fn)(void);
typedef struct parakeet_context *(*pk_init_fn)(const char *, struct parakeet_context_params);
typedef struct parakeet_full_params (*pk_default_full_fn)(int);
typedef int (*pk_full_fn)(struct parakeet_context *, struct parakeet_full_params, const float *, int);
typedef int (*pk_n_segments_fn)(struct parakeet_context *);
typedef const char *(*pk_segment_text_fn)(struct parakeet_context *, int);
typedef void (*pk_free_fn)(struct parakeet_context *);
typedef void (*pk_log_set_fn)(ggml_log_cb cb, void *user_data);

struct WhisperParakeetHandle {
    struct parakeet_context *ctx;
    pk_default_full_fn default_full;
    pk_full_fn full;
    pk_n_segments_fn n_segments;
    pk_segment_text_fn segment_text;
    pk_free_fn free_ctx;
};

static pthread_mutex_t g_backend_lock = PTHREAD_MUTEX_INITIALIZER;
static int g_backends_loaded = 0;

static void whisper_noop_log(int level, const char *text, void *user_data) {
    (void)level;
    (void)text;
    (void)user_data;
}

WhisperParakeetHandle *whisper_parakeet_open(const char *ggml_lib_path,
                                             const char *ggml_base_lib_path,
                                             const char *backend_dir,
                                             const char *parakeet_lib_path,
                                             const char *model_path) {
    if (!ggml_lib_path || !ggml_base_lib_path || !backend_dir || !parakeet_lib_path || !model_path) {
        return NULL;
    }

    pthread_mutex_lock(&g_backend_lock);
    if (!g_backends_loaded) {
        void *base_lib = dlopen(ggml_base_lib_path, RTLD_NOW | RTLD_GLOBAL);
        if (base_lib) {
            ggml_log_set_fn set_log = (ggml_log_set_fn)dlsym(base_lib, "ggml_log_set");
            if (set_log) set_log(whisper_noop_log, NULL);
        }
        void *ggml_lib = dlopen(ggml_lib_path, RTLD_NOW | RTLD_GLOBAL);
        if (!ggml_lib) {
            pthread_mutex_unlock(&g_backend_lock);
            return NULL;
        }
        ggml_load_backends_fn load_all = (ggml_load_backends_fn)dlsym(ggml_lib, "ggml_backend_load_all_from_path");
        if (!load_all) {
            pthread_mutex_unlock(&g_backend_lock);
            return NULL;
        }
        load_all(backend_dir);
        g_backends_loaded = 1;
    }
    pthread_mutex_unlock(&g_backend_lock);

    void *pk_lib = dlopen(parakeet_lib_path, RTLD_NOW | RTLD_LOCAL);
    if (!pk_lib) return NULL;

    pk_log_set_fn pk_log = (pk_log_set_fn)dlsym(pk_lib, "parakeet_log_set");
    if (pk_log) pk_log(whisper_noop_log, NULL);

    pk_default_ctx_fn default_ctx = (pk_default_ctx_fn)dlsym(pk_lib, "parakeet_context_default_params");
    pk_init_fn init_fn = (pk_init_fn)dlsym(pk_lib, "parakeet_init_from_file_with_params");
    pk_default_full_fn default_full = (pk_default_full_fn)dlsym(pk_lib, "parakeet_full_default_params");
    pk_full_fn full_fn = (pk_full_fn)dlsym(pk_lib, "parakeet_full");
    pk_n_segments_fn n_segments = (pk_n_segments_fn)dlsym(pk_lib, "parakeet_full_n_segments");
    pk_segment_text_fn segment_text = (pk_segment_text_fn)dlsym(pk_lib, "parakeet_full_get_segment_text");
    pk_free_fn free_ctx = (pk_free_fn)dlsym(pk_lib, "parakeet_free");

    if (!default_ctx || !init_fn || !default_full || !full_fn || !n_segments || !segment_text || !free_ctx) {
        return NULL;
    }

    struct parakeet_context_params cp = default_ctx();
    cp.use_gpu = true;
    struct parakeet_context *ctx = init_fn(model_path, cp);
    if (!ctx) return NULL;

    WhisperParakeetHandle *handle = (WhisperParakeetHandle *)calloc(1, sizeof(WhisperParakeetHandle));
    if (!handle) {
        free_ctx(ctx);
        return NULL;
    }
    handle->ctx = ctx;
    handle->default_full = default_full;
    handle->full = full_fn;
    handle->n_segments = n_segments;
    handle->segment_text = segment_text;
    handle->free_ctx = free_ctx;
    return handle;
}

int whisper_parakeet_transcribe(WhisperParakeetHandle *handle,
                                const float *samples,
                                int n_samples,
                                int n_threads,
                                bool is_live_caption,
                                char *out_buf,
                                size_t out_cap) {
    if (!handle || !handle->ctx || !samples || n_samples <= 0 || !out_buf || out_cap == 0) {
        return -1;
    }
    struct parakeet_full_params fp = handle->default_full(0);
    fp.n_threads = n_threads > 0 ? n_threads : 4;
    if (is_live_caption) fp.abort_callback = whisper_live_captions_should_abort;
    if (handle->full(handle->ctx, fp, samples, n_samples) != 0) {
        return -1;
    }

    size_t written = 0;
    out_buf[0] = '\0';
    int count = handle->n_segments(handle->ctx);
    for (int i = 0; i < count; i++) {
        const char *seg = handle->segment_text(handle->ctx, i);
        if (!seg) continue;
        size_t len = strlen(seg);
        if (written + len >= out_cap) {
            len = out_cap - 1 - written;
        }
        if (len > 0) {
            memcpy(out_buf + written, seg, len);
            written += len;
            out_buf[written] = '\0';
        }
        if (written + 1 >= out_cap) break;
    }
    return (int)written;
}

void whisper_parakeet_close(WhisperParakeetHandle *handle) {
    if (!handle) return;
    if (handle->ctx && handle->free_ctx) {
        handle->free_ctx(handle->ctx);
    }
    free(handle);
}
