#ifndef WHISPER_CAPTURE_H
#define WHISPER_CAPTURE_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// First-party bounded single-producer/single-consumer slot queue.
// Producer fills a slot before publishing; consumer releases only after reading.
// No allocation, locks, waits or audio data inside queue operations.
typedef struct WhisperCaptureRing WhisperCaptureRing;
WhisperCaptureRing *whisper_capture_create(uint32_t capacity);
void whisper_capture_destroy(WhisperCaptureRing *ring);
int32_t whisper_capture_begin_write(WhisperCaptureRing *ring);
void whisper_capture_commit_write(WhisperCaptureRing *ring);
int32_t whisper_capture_begin_read(WhisperCaptureRing *ring);
void whisper_capture_commit_read(WhisperCaptureRing *ring);
// Lock-free latest-value mailbox for scalar UI telemetry from the audio producer.
int whisper_level_is_lock_free(void);
void whisper_level_store(float level);
float whisper_level_load(void);
// Frame-rate-independent asymmetric response, with long pauses capped at 50 ms.
double whisper_level_step(double current, double target, double delta);

void whisper_live_captions_set_active(bool active);
bool whisper_live_captions_should_abort(void *user_data);

typedef struct WhisperParakeetHandle WhisperParakeetHandle;
WhisperParakeetHandle *whisper_parakeet_open(const char *ggml_lib_path,
                                             const char *ggml_base_lib_path,
                                             const char *backend_dir,
                                             const char *parakeet_lib_path,
                                             const char *model_path);
int whisper_parakeet_transcribe(WhisperParakeetHandle *handle,
                                const float *samples,
                                int n_samples,
                                int n_threads,
                                bool is_live_caption,
                                char *out_buf,
                                size_t out_cap);
void whisper_parakeet_close(WhisperParakeetHandle *handle);

typedef struct WhisperCohereHandle WhisperCohereHandle;
WhisperCohereHandle *whisper_cohere_open(const char *transcribe_lib_path, const char *model_path);
const char *whisper_cohere_transcribe(WhisperCohereHandle *handle, const float *samples, int n_samples,
                                      bool is_live_caption);
void whisper_cohere_close(WhisperCohereHandle *handle);
#endif
