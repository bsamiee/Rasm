#pragma once

#include <cmath>

#include "data/parameters/vectors.h"

namespace graphics::shading {

// --- [TYPES] ---------------------------------------------------------------------------

struct Vector3 {
    double x;
    double y;
    double z;

    static auto of(simd_double2 point, double depth) -> Vector3 { return {point.x, point.y, depth}; }

    static auto of(packed_float3 point) -> Vector3 { return {double{point.x}, double{point.y}, double{point.z}}; }

    auto xy() const -> simd_double2 { return {x, y}; }

    auto packed() const -> packed_float3 { return {.x = static_cast<float>(x), .y = static_cast<float>(y), .z = static_cast<float>(z)}; }

    auto operator+(const Vector3& other) const -> Vector3 { return {x + other.x, y + other.y, z + other.z}; }

    auto operator-(const Vector3& other) const -> Vector3 { return {x - other.x, y - other.y, z - other.z}; }

    auto operator-() const -> Vector3 { return {-x, -y, -z}; }

    auto operator*(double scale) const -> Vector3 { return {x * scale, y * scale, z * scale}; }

    friend auto operator*(double scale, const Vector3& value) -> Vector3 { return value * scale; }

    auto operator/(double scale) const -> Vector3 { return {x / scale, y / scale, z / scale}; }

    auto dot(const Vector3& other) const -> double { return x * other.x + y * other.y + z * other.z; }

    auto cross(const Vector3& other) const -> Vector3 { return {y * other.z - z * other.y, z * other.x - x * other.z, x * other.y - y * other.x}; }

    auto length() const -> double { return std::sqrt(dot(*this)); }
};

}
