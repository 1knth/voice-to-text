#include "WhisperCapture.h"
#include <dlfcn.h>
#include <stdbool.h>
#include <stdlib.h>

struct transcribe_session;

struct transcribe_run_params {
    uint64_t struct_size;
    int task;
    int timestamps;
    int pnc;
    int itn;
    int diarize;
    const char *language;
    const char *target_language;
    bool keep_special_tags;
    const void *family;
    int32_t spec_k_drafts;
    const char *const *vocabulary;
    int32_t n_vocabulary;
    const char *prompt;
    const char *prefix;
    int transcript_style;
};

enum { TRANSCRIBE_OK = 0, TRANSCRIBE_ABI_RUN_PARAMS = 2, TRANSCRIBE_TIMESTAMPS_NONE = 0, TRANSCRIBE_TRANSCRIPT_STYLE_CLEAN = 2 };

typedef void (*tc_log_set_fn)(void (*callback)(int, const char *, void *), void *user_data);
typedef int (*tc_open_fn)(const char *, const void *, const void *, struct transcribe_session **);
typedef void (*tc_run_params_init_fn)(struct transcribe_run_params *);
typedef int (*tc_run_fn)(struct transcribe_session *, const float *, int, const struct transcribe_run_params *);
typedef void (*tc_set_abort_fn)(struct transcribe_session *, bool (*callback)(void *), void *user_data);
typedef const char *(*tc_full_text_fn)(const struct transcribe_session *);
typedef void (*tc_session_free_fn)(struct transcribe_session *);

struct WhisperCohereHandle {
    struct transcribe_session *session;
    struct transcribe_run_params params;
    tc_run_fn run;
    tc_set_abort_fn set_abort;
    tc_full_text_fn full_text;
    tc_session_free_fn free_session;
};

WhisperCohereHandle *whisper_cohere_open(const char *transcribe_lib_path, const char *model_path) {
    void *library = dlopen(transcribe_lib_path, RTLD_NOW | RTLD_LOCAL);
    if (!library) return NULL;

    tc_log_set_fn log_set = (tc_log_set_fn)dlsym(library, "transcribe_log_set");
    tc_open_fn open_session = (tc_open_fn)dlsym(library, "transcribe_open");
    tc_run_params_init_fn params_init = (tc_run_params_init_fn)dlsym(library, "transcribe_run_params_init");
    tc_run_fn run = (tc_run_fn)dlsym(library, "transcribe_run");
    tc_set_abort_fn set_abort = (tc_set_abort_fn)dlsym(library, "transcribe_set_abort_callback");
    tc_full_text_fn full_text = (tc_full_text_fn)dlsym(library, "transcribe_full_text");
    tc_session_free_fn free_session = (tc_session_free_fn)dlsym(library, "transcribe_session_free");
    size_t (*struct_size)(int) = (size_t (*)(int))dlsym(library, "transcribe_abi_struct_size");
    if (!log_set || !open_session || !params_init || !run || !set_abort || !full_text ||
        !free_session || !struct_size) {
        return NULL;
    }
    if (struct_size(TRANSCRIBE_ABI_RUN_PARAMS) != sizeof(struct transcribe_run_params)) return NULL;

    log_set(NULL, NULL);
    struct transcribe_session *session = NULL;
    if (open_session(model_path, NULL, NULL, &session) != TRANSCRIBE_OK) return NULL;

    WhisperCohereHandle *handle = calloc(1, sizeof(WhisperCohereHandle));
    if (!handle) {
        free_session(session);
        return NULL;
    }
    handle->session = session;
    handle->run = run;
    handle->set_abort = set_abort;
    handle->full_text = full_text;
    handle->free_session = free_session;
    params_init(&handle->params);
    handle->params.language = "en";
    handle->params.timestamps = TRANSCRIBE_TIMESTAMPS_NONE;
    handle->params.transcript_style = TRANSCRIBE_TRANSCRIPT_STYLE_CLEAN;
    return handle;
}

const char *whisper_cohere_transcribe(WhisperCohereHandle *handle, const float *samples, int n_samples,
                                      bool is_live_caption) {
    handle->set_abort(handle->session, is_live_caption ? whisper_live_captions_should_abort : NULL, NULL);
    if (handle->run(handle->session, samples, n_samples, &handle->params) != TRANSCRIBE_OK) return NULL;
    return handle->full_text(handle->session);
}

void whisper_cohere_close(WhisperCohereHandle *handle) {
    handle->free_session(handle->session);
    free(handle);
}
