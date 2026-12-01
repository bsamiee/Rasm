#pragma once

// --- [MODELS] --------------------------------------------------------------------------

typedef struct LensDistortionTerms {
    float K1;
    float K2;
    float P1;
    float P2;
    float K3;
    float Fold;
} LensDistortionTerms;
