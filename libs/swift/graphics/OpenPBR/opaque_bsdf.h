#pragma once

#include <metal_stdlib>

namespace openpbr {

using metal::abs;
using metal::acos;
using metal::all;
using metal::any;
using metal::clamp;
using metal::cos;
using metal::cross;
using metal::dot;
using metal::exp;
using metal::floor;
using metal::length;
using metal::log;
using metal::max;
using metal::min;
using metal::mix;
using metal::normalize;
using metal::pow;
using metal::reflect;
using metal::saturate;
using metal::sin;
using metal::smoothstep;
using metal::sqrt;
using metal::vec;

namespace opaque {

constexpr constant bool EnableTranslucency = false;
constexpr constant bool EnableThinWall = false;
constexpr constant bool EnableDispersion = false;
constexpr constant bool EnableMetallic = true;
constexpr constant bool EnableThinFilm = true;
constexpr constant bool EnableSheenAndCoat = true;

}

#define OPENPBR_GET_SPECIALIZATION_CONSTANT(name) opaque::name
#include <openpbr.h>
#undef OPENPBR_GET_SPECIALIZATION_CONSTANT

}
