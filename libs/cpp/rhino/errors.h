#pragma once

#include <stdint.h>

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rhino_status : uint32_t {
    rhino_status_done,
    rhino_status_declined,
    rhino_status_missing,
    rhino_status_invalid,
    rhino_status_out_of_range,
    rhino_status_mismatched,
    rhino_status_circular,
    rhino_status_unsupported,
    rhino_status_out_of_memory,
    rhino_status_failed
} rhino_status;
