#pragma once

#include <cmath>

#include "data/parameters/vectors.h"

namespace graphics::shading {

// --- [TYPES] ---------------------------------------------------------------------------

struct Vector3 {
    double x;
    double y;
    double z;

    static auto of(simd_double2 point, double depth) -> Vector3 { return {.x = point.x, .y = point.y, .z = depth}; }

    static auto of(packed_float3 point) -> Vector3 { return {.x = double{point.x}, .y = double{point.y}, .z = double{point.z}}; }

    auto xy() const -> simd_double2 { return {x, y}; }

    auto packed() const -> packed_float3 { return {.x = static_cast<float>(x), .y = static_cast<float>(y), .z = static_cast<float>(z)}; }

    auto operator+(const Vector3& other) const -> Vector3 { return {.x = x + other.x, .y = y + other.y, .z = z + other.z}; }

    auto operator-(const Vector3& other) const -> Vector3 { return {.x = x - other.x, .y = y - other.y, .z = z - other.z}; }

    auto operator-() const -> Vector3 { return {.x = -x, .y = -y, .z = -z}; }

    auto operator*(double scale) const -> Vector3 { return {.x = x * scale, .y = y * scale, .z = z * scale}; }

    friend auto operator*(double scale, const Vector3& value) -> Vector3 { return value * scale; }

    auto operator/(double scale) const -> Vector3 { return {.x = x / scale, .y = y / scale, .z = z / scale}; }

    auto dot(const Vector3& other) const -> double { return x * other.x + y * other.y + z * other.z; }

    auto cross(const Vector3& other) const -> Vector3 { return {.x = y * other.z - z * other.y, .y = z * other.x - x * other.z, .z = x * other.y - y * other.x}; }

    auto length() const -> double { return std::sqrt(dot(*this)); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto packed(simd_float3 value) -> packed_float3 { return {.x = value.x, .y = value.y, .z = value.z}; }

constexpr auto unpacked(packed_float3 value) -> simd_float3 { return {value.x, value.y, value.z}; }

}
