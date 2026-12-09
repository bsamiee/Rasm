#pragma once

// --- [CONSTANTS] -----------------------------------------------------------------------

#ifdef __METAL_VERSION__
#define GRADIENT_CONSTANT constexpr constant
#else
#define GRADIENT_CONSTANT static const
#endif

GRADIENT_CONSTANT float GradientScaleOne = 0.25F;
GRADIENT_CONSTANT float GradientScaleTwo = 0.6616F;
GRADIENT_CONSTANT float GradientScaleThree = 0.982F;
GRADIENT_CONSTANT float GradientScaleFour = 0.8344F;

GRADIENT_CONSTANT float LargestSlopeOne = 8.0F;
GRADIENT_CONSTANT float LargestSlopeTwo = 3.0F;
GRADIENT_CONSTANT float LargestSlopeThree = 2.0F;
GRADIENT_CONSTANT float LargestSlopeFour = 3.0F;
