#pragma once

#include "primitives.h" // IWYU pragma: export
#ifndef __METAL_VERSION__
#include <stdint.h>
#ifdef __cplusplus
#include <cmath> // IWYU pragma: export
#elif __STDC_HOSTED__ && __has_include(<math.h>)
#include <math.h> // IWYU pragma: export
#else
#include <float.h> // IWYU pragma: export
#endif
#endif

// --- [VALUES] --------------------------------------------------------------------------

#ifdef __METAL_VERSION__
#define ANNOTATED(...)
#define PRESET constant
#else
#define ANNOTATED(...) [[clang::annotate(__VA_ARGS__)]]
#define PRESET static const
#endif

#define PARAMETER(unit, least, most, meaning) ANNOTATED("parameter", unit, least, most, meaning)
#define USUAL(least, most) ANNOTATED("usual", least, most)
#define COLOR(meaning) ANNOTATED("color", parameter_unit_one, 0.0F, 1.0F, meaning, 3)
#define REFLECTANCE(meaning) ANNOTATED("color", parameter_unit_one, 0.0F, 1.1F, meaning, 3)
#define TINT(meaning) ANNOTATED("color", parameter_unit_one, 0.0F, 16.0F, meaning, 3)
#define MEANING(text) ANNOTATED("meaning", text)

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum parameter_unit : uint32_t {
    parameter_unit_one,
    parameter_unit_meter,
    parameter_unit_micrometer,
    parameter_unit_per_meter,
    parameter_unit_radian,
    parameter_unit_year,
    parameter_unit_kelvin,
    parameter_unit_candela_per_square_meter,
    parameter_unit_second,
    parameter_unit_hertz,
    parameter_unit_per_square_meter
} parameter_unit;

// --- [OPERATIONS] ----------------------------------------------------------------------

#if !defined(__METAL_VERSION__) && __STDC_HOSTED__
static inline const char* _Nonnull parameter_unit_code(const parameter_unit unit) {
    switch (unit) {
    case parameter_unit_one:
        return "1";
    case parameter_unit_meter:
        return "m";
    case parameter_unit_micrometer:
        return "um";
    case parameter_unit_per_meter:
        return "m-1";
    case parameter_unit_radian:
        return "rad";
    case parameter_unit_year:
        return "a";
    case parameter_unit_kelvin:
        return "K";
    case parameter_unit_candela_per_square_meter:
        return "cd/m2";
    case parameter_unit_second:
        return "s";
    case parameter_unit_hertz:
        return "Hz";
    case parameter_unit_per_square_meter:
        return "m-2";
    }
    return "";
}
#endif
