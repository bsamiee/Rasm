#pragma once

#include "primitives.h" // IWYU pragma: export
#if defined(__cplusplus) && !defined(__METAL_VERSION__)
#include <cmath> // IWYU pragma: export
#elif !defined(__METAL_VERSION__) && __STDC_HOSTED__ && __has_include(<math.h>)
#include <math.h> // IWYU pragma: export
#elif !defined(__METAL_VERSION__)
#include <float.h> // IWYU pragma: export
#endif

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
    parameter_unit_hertz
} parameter_unit;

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

// --- [OPERATIONS] ----------------------------------------------------------------------

#if !defined(__METAL_VERSION__) && __STDC_HOSTED__
static inline const char* parameter_unit_code(const parameter_unit unit) {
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
    }
    return "";
}
#endif
