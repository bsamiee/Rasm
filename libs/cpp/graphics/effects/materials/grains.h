#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/materials/field.h"
#include "graphics/materials/aggregates/packing.h"
#include "graphics/shading/fields.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Disc_moments {
    float area;
    float2 first;
    float2 squares;

    auto radial_second() const -> float { return squares.x + squares.y; }

    auto operator+(const Disc_moments other) const -> Disc_moments { return {area + other.area, first + other.first, squares + other.squares}; }

    auto operator*(const float weight) const -> Disc_moments { return {area * weight, first * weight, squares * weight}; }

    auto bowl(const float radius) const -> float2 {
        const float radial = safe_div(radial_second(), radius * radius);
        return float2(metal::fdim(area, radial), 2.0F * metal::fdim(radial, metal::length_squared(safe_div(first, float2(radius)))));
    }
};

struct Surface_moments {
    float4 pigment;
    float3 coverage;
    float2 slope;
    float height;
    float energy;

    static auto depression(
        const Disc_moments disk, const float radius, const float curvature, const float4 pigment, const float2 stretch = float2(1.0F), const metal::float2x2 frame = metal::float2x2(1.0F))
        -> Surface_moments {
        const float height = -curvature * metal::max(0.0F, metal::fma(radius * radius, disk.area, -disk.radial_second()));
        const float2 scale = 2.0F * curvature * stretch;
        return {pigment * disk.area, float3(disk.area, 0.0F, 0.0F), (disk.first * scale) * frame, height, metal::dot(disk.squares, scale * scale)};
    }

    auto operator+(const Surface_moments other) const -> Surface_moments {
        return {pigment + other.pigment, coverage + other.coverage, slope + other.slope, height + other.height, energy + other.energy};
    }

    auto operator*(const float weight) const -> Surface_moments { return {pigment * weight, coverage * weight, slope * weight, height * weight, energy * weight}; }

    auto cavity(const Surface_moments other) const -> Surface_moments {
        const bool deeper = height * other.coverage.x <= other.height * coverage.x;
        const Surface_moments near = deeper ? *this : other;
        return near + (deeper ? other : *this) * (1.0F - near.coverage.x);
    }

    auto variance() const -> float { return metal::fdim(energy, metal::length_squared(slope)); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto uniform_mean_square(const float2 range) -> float { return (metal::dot(range, range) + range.x * range.y) / 3.0F; }

static inline auto circular_segment(const float half_angle, const float triangle) -> float {
    const float square = half_angle * half_angle;
    return half_angle < 0.25F ? half_angle * square * (2.0F / 3.0F - square * (2.0F / 15.0F - square * (4.0F / 315.0F))) : half_angle - triangle;
}

static inline auto disc_moments(const float2 point, const float2 dx, const float2 dy, const float radius) -> Disc_moments {
#pragma METAL fp math_mode(safe)

    struct Path {
        float2 pivot;
        float2 end;
        Disc_moments moments;
        bool open;
    };

    const float2 p = point / radius;
    const float2 x = dx / radius;
    const float2 scaled = dy / radius;
    const float orientation = wedge(x, scaled);
    const float2 y = metal::copysign(1.0F, orientation) * scaled;
    const metal::float2x2 basis(x, y);
    const float2 right = 0.5F * (x + y);
    const float2 left = 0.5F * (y - x);
    const float det = metal::abs(orientation);
    const float2 diagonal(metal::length_squared(right), metal::length_squared(left));
    const float bound = metal::sqrt(metal::max(diagonal.x, diagonal.y));
    const float density = det > (2.0F * FLT_EPSILON * FLT_EPSILON) * bound ? 1.0F / det : 0.0F;
    const float2 corners = diagonal + 2.0F * metal::abs(p * metal::float2x2(right, left));
    const float furthest = metal::length_squared(p) + metal::max(corners.x, corners.y);
    const bool apart = metal::length(p) - bound >= 1.0F;
    const bool centered = metal::all(metal::abs(float2(wedge(x, p), wedge(p, y))) <= 0.5F * det);
    const auto triangle = [&](const float2 pivot, const float2 a, const float2 b) -> Disc_moments {
        const float2 origin = p + basis * pivot;
        const float2 start = p + basis * a;
        const float2 end = p + basis * b;
        const float2 sum = origin + start + end;
        const float twice = wedge(a - pivot, b - pivot);
        return {0.5F * twice, (twice / 6.0F) * sum, (twice / 24.0F) * (origin * origin + start * start + end * end + sum * sum)};
    };
    const auto cap = [&](const float2 from, const float2 to) {
        const float2 origin = p + basis * from;
        const float2 chord = basis * (to - from);
        const float span = metal::length(chord);
        const auto bulge = [&]() -> Disc_moments {
            const float2 normal = float2(chord.y, -chord.x) / span;
            const float sine = 0.5F * span;
            const float facing = metal::dot(origin, normal);
            const float cosine = centered ? facing : metal::abs(facing);
            const float cube = sine * sine * sine;
            const float area = circular_segment(metal::precise::atan2(sine, cosine), sine * cosine);
            return {area, (2.0F / 3.0F * cube) * normal, 0.25F * area + (cube * cosine) * (2.0F / 3.0F * normal * normal - 1.0F / 6.0F)};
        };
        return span > 0.0F && density > 0.0F ? bulge() * density : Disc_moments{};
    };
    const auto edge = [&](const uint index, const Path held) {
        const bool rising = (index & 1U) != 0U;
        const float2 step = (1.0F - float(index & 2U)) * float2(!rising, rising);
        const float2 midpoint = 0.5F * float2(step.y, -step.x);
        const float2 along = basis * step;
        const float2 origin = p + basis * midpoint;
        const float inverse = safe_div(1.0F, metal::length(along));
        const float2 direction = along * inverse;
        const float distance = wedge(origin, direction);
        const float center = -metal::dot(origin, direction);
        const float chord = metal::sqrt(metal::max(metal::fma(-distance, distance, 1.0F), 0.0F));
        const float inset = distance * distance / (1.0F + chord);
        const float2 roots = metal::abs(center) > 0.5F ? (center + float2(-1.0F, 1.0F)) + float2(inset, -inset) : center + float2(-chord, chord);
        const float2 t = metal::clamp(inverse * roots, -0.5F, 0.5F);
        const auto crossed = [&] {
            const float2 start = midpoint + t.x * step;
            const float2 end = midpoint + t.y * step;
            const float2 pivot = held.open ? held.pivot : start;
            const float2 last = held.open ? held.end : start;
            return Path{pivot, end, held.moments + triangle(pivot, last, start) + triangle(pivot, start, end) + cap(last, start), true};
        };
        return t.x < t.y ? crossed() : held;
    };
    const auto clipped = [&] {
        const Path path = fold(0U, 4U, 1U, Path{}, edge);
        return path.open ? path.moments + cap(path.end, path.pivot) : Disc_moments{1.0F, float2(0.0F), float2(0.25F)} * (M_PI_F * density * float(centered));
    };
    const Disc_moments inside{1.0F, p, p * p + (x * x + y * y) / 12.0F};
    const Disc_moments found = furthest <= 1.0F ? inside : apart ? Disc_moments{} : clipped();
    const float covered = metal::saturate(found.area);
    const Disc_moments held{covered, found.first * radius, metal::max(found.squares, 0.0F)};
    const float second = held.radial_second();
    return {held.area, held.first, (radius * radius * safe_div(metal::min(covered, second), second)) * held.squares};
}

template <typename Value, typename Sample, typename Average>
static inline auto disc_population(const Chart_footprint footprint, const Value empty, const Sample sample, const Average average) -> Value {
    const float aperture = footprint.reach();
    const auto gathered = [&] {
        return footprint.cells(float2(0.0F), empty, [&](const float2 cell, const float2 local, const Value held) {
            const float2 outside = metal::max(metal::abs(local - 0.5F) - 0.5F, 0.0F);
            return metal::length_squared(outside) <= aperture * aperture ? held + sample(cell, local) : held;
        });
    };
    return crossfade(1.0F - metal::smoothstep(0.5F, 1.0F, aperture), gathered, average);
}

template <typename Color>
static inline auto stone_moments(const material_packing stock, const Surface_location at, const material_exposure exposure, const float relief, const Color color) -> Surface_moments {
    const Packed found = stock(at, exposure, level_recess(exposure.recess), unobstructed);
    const float share = found.share.value;
    const float solid = found.lost() ? 0.0F : share;
    const float size = stock.grading.openings[found.grade];
    const float4 mark = unit_draws(pcg(uint4(found.element, 1U, 2U, 3U)));
    const float4 fine = found.unresolved * (1.0F - share);
    const float4 tint = solid > 0.0F ? color(found.grade, mark, found.stock.point / size, at.footprint() / size) * solid : float4(0.0F);
    const float4 mean = fold(0U, uint(material_packing_grades), 1U, tint, [&](const uint grade, const float4 sum) {
        return fine[grade] > 0.0F ? sum + color(grade, float4(0.5F), float3(0.0F), INFINITY) * fine[grade] : sum;
    });
    const float2 covered = float2(fine.x + fine.y, fine.z + fine.w) + solid * float2(found.grade < 2U, found.grade >= 2U);
    const float energy = safe_div(found.relief.slope_variance, at.footprint() * at.footprint());
    return {mean, float3(covered, share - solid), float2(0.0F), found.relief.value + relief * (covered.x + covered.y), energy};
}

static inline auto angular_shape(const float angularity) -> material_particle_shape {
    const material_particle_shape rounded = material_particle_shape_river;
    const material_particle_shape broken = material_particle_shape_crushed;
    const auto between = [&](const auto from, const auto to) { return metal::mix(from, to, angularity); };
    return {between(rounded.flatness, broken.flatness), between(rounded.elongation, broken.elongation), between(rounded.roundness, broken.roundness), between(rounded.facets, broken.facets), between(rounded.breakage, broken.breakage)};
}

#endif
