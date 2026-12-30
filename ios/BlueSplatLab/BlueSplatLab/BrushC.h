// Blue Splat Lab: C view of brush-c (apps/brush-c/src/lib.rs, Brush d43bd1e + blue-splat/ios).
// Keep in sync with the Rust #[repr(C)] types.
#pragma once
#include <stdint.h>

typedef enum {
    BrushTrainSuccess = 0,
    BrushTrainError = 1,
} BrushTrainExitCode;

// Rust `#[repr(C)] enum ProgressMessage { NewProcess, Training { iter: u32 }, DoneTraining }`
// = u32 tag followed by the payload union.
typedef struct {
    uint32_t tag;   // 0 NewProcess, 1 Training, 2 DoneTraining
    uint32_t iter;  // valid when tag == 1
} BrushProgressMessage;

typedef struct {
    uint32_t total_train_steps;
    uint32_t refine_every;
    uint32_t max_resolution;
    uint32_t export_every;
    const char *output_path;
    uint32_t max_splats;   // 0 = Brush default
    uint32_t eval_every;   // 0 = never (evaluation spikes memory on the phone)
    uint32_t cache_mb;     // image cache budget, MB (0 = Brush default 6 GiB)
    uint32_t subsample_frames; // every Nth frame (0/1 = all)
} BrushTrainOptions;

typedef void (*BrushProgressCallback)(BrushProgressMessage message, void *user_data);

BrushTrainExitCode train_and_save(const char *dataset_path,
                                  const BrushTrainOptions *options,
                                  BrushProgressCallback progress_callback,
                                  void *user_data);

// Blue Splat patch: last error message (null if none). Valid until the next train_and_save.
const char *brush_last_error(void);
