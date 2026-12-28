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
#define ANNOTATED(name, ...)
#define PRESET constant
#else
#define ANNOTATED(name, ...) [[clang::annotate(name, name, __VA_ARGS__)]]
#define PRESET static const
#endif

#define PARAMETER(unit, least, most, meaning) ANNOTATED("parameter", unit, least, most, meaning)
#define USUAL(least, most) ANNOTATED("usual", least, most)
#define COLOR(meaning) ANNOTATED("color", parameter_unit_one, 0.0F, 1.0F, meaning)
#define REFLECTANCE(meaning) ANNOTATED("color", parameter_unit_one, 0.0F, 1.1F, meaning)
#define TINT(meaning) ANNOTATED("color", parameter_unit_one, 0.0F, 16.0F, meaning)
#define MEANING(text) ANNOTATED("meaning", text)
#define UCUM(code) ANNOTATED("ucum", code)

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum parameter_unit : uint32_t {
    parameter_unit_one UCUM("1"),
    parameter_unit_meter UCUM("m"),
    parameter_unit_micrometer UCUM("um"),
    parameter_unit_per_meter UCUM("m-1"),
    parameter_unit_per_square_meter UCUM("m-2"),
    parameter_unit_radian UCUM("rad"),
    parameter_unit_second UCUM("s"),
    parameter_unit_year UCUM("a"),
    parameter_unit_hertz UCUM("Hz"),
    parameter_unit_per_second UCUM("s-1"),
    parameter_unit_meter_per_second UCUM("m.s-1"),
    parameter_unit_meter_per_second_squared UCUM("m.s-2"),
    parameter_unit_square_meter_per_second UCUM("m2.s-1"),
    parameter_unit_radian_per_second UCUM("rad.s-1"),
    parameter_unit_kilogram_per_meter UCUM("kg.m-1"),
    parameter_unit_kilogram_per_square_meter UCUM("kg.m-2"),
    parameter_unit_kilogram_per_cubic_meter UCUM("kg.m-3"),
    parameter_unit_kilogram_per_meter_to_the_fourth UCUM("kg.m-4"),
    parameter_unit_square_meter_per_kilogram UCUM("m2.kg-1"),
    parameter_unit_milligram_per_square_meter_day UCUM("mg.m-2.d-1"),
    parameter_unit_newton_per_meter UCUM("N.m-1"),
    parameter_unit_newton_per_cubic_meter UCUM("N.m-3"),
    parameter_unit_pascal UCUM("Pa"),
    parameter_unit_pascal_second UCUM("Pa.s"),
    parameter_unit_kelvin UCUM("K"),
    parameter_unit_per_kelvin UCUM("K-1"),
    parameter_unit_joule UCUM("J"),
    parameter_unit_joule_per_square_meter UCUM("J.m-2"),
    parameter_unit_joule_per_kilogram UCUM("J.kg-1"),
    parameter_unit_joule_per_kilogram_kelvin UCUM("J.kg-1.K-1"),
    parameter_unit_watt_per_square_meter UCUM("W.m-2"),
    parameter_unit_watt_per_cubic_meter UCUM("W.m-3"),
    parameter_unit_watt_per_steradian UCUM("W.sr-1"),
    parameter_unit_watt_per_square_meter_steradian UCUM("W.m-2.sr-1"),
    parameter_unit_watt_per_cubic_meter_steradian UCUM("W.m-3.sr-1"),
    parameter_unit_candela_per_square_meter UCUM("cd.m-2"),
    parameter_unit_stop UCUM("{stop}") MEANING("Doublings of light"),
    parameter_unit_short_side UCUM("{short_side}") MEANING("Share of the whole picture's shorter side"),
    parameter_unit_drawing UCUM("{drawing}") MEANING("Length in the units of the page or the points supplied, until a host places them"),
    parameter_unit_pixel UCUM("{pixel}") MEANING("Pixels of the picture written")
} parameter_unit;
