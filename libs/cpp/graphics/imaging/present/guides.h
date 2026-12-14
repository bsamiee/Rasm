#pragma once

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Depth_meters {
    float meters;
} Depth_meters;

static_assert(sizeof(Depth_meters) == 4U && alignof(Depth_meters) == 4U);
