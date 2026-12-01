#pragma once

// --- [CONSTANTS] -----------------------------------------------------------------------

#ifdef __METAL_VERSION__
#define GRADIENT_CONSTANT constexpr constant
#else
#define GRADIENT_CONSTANT static const
#endif

GRADIENT_CONSTANT float GradientScaleOne = 0.25f;
GRADIENT_CONSTANT float GradientScaleTwo = 0.6616f;
GRADIENT_CONSTANT float GradientScaleThree = 0.982f;
GRADIENT_CONSTANT float GradientScaleFour = 0.8344f;

GRADIENT_CONSTANT float LargestSlopeOne = 8.0f;
GRADIENT_CONSTANT float LargestSlopeTwo = 3.0f;
GRADIENT_CONSTANT float LargestSlopeThree = 2.0f;
GRADIENT_CONSTANT float LargestSlopeFour = 3.0f;
