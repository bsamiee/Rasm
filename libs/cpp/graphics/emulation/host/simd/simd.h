#pragma once
#pragma clang system_header

#if __has_include_next(<simd/simd.h>)
#include_next <simd/simd.h>
#else
#include "graphics/shading/vectors.h" // IWYU pragma: export
#endif
