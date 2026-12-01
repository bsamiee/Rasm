#pragma once

#include <Hash.h>
#include <ShaderTypes.h>

// --- [MODELS] --------------------------------------------------------------------------

typedef struct VideoSync {
    float Interlace;
    float Jitter;
    float Wrinkle;
    float WrinkleBand;
    float Switching;
    float SwitchBand;
    float Crest;
    float Bounce;
    int32_t Lines;
    SeedParameters Seed;
} VideoSync;
