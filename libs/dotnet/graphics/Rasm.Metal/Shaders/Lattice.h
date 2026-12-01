#pragma once

// --- [CONSTANTS] -----------------------------------------------------------------------

#ifdef __METAL_VERSION__
#define LATTICE_CONSTANT constexpr constant
#else
#define LATTICE_CONSTANT static const
#endif

LATTICE_CONSTANT float LatticeScaleOne = 0.25f;
LATTICE_CONSTANT float LatticeScaleTwo = 0.6616f;
LATTICE_CONSTANT float LatticeScaleThree = 0.982f;
LATTICE_CONSTANT float LatticeScaleFour = 0.8344f;

LATTICE_CONSTANT float LargestSlopeOne = 8.0f;
LATTICE_CONSTANT float LargestSlopeTwo = 3.0f;
LATTICE_CONSTANT float LargestSlopeThree = 2.0f;
LATTICE_CONSTANT float LargestSlopeFour = 3.0f;
