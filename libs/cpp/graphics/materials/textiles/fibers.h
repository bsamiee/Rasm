#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_fiber {
    float diameter PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Diameter of a fiber, 0 for a solid strand, which keeps the surface it is laid on") USUAL(0.00001F, 0.00005F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness along a fiber: filament silk low, scaled wool high") USUAL(0.2F, 0.6F);
    float ior PARAMETER(parameter_unit_one, 1.0F, 2.5F, "Refractive index") USUAL(1.46F, 1.64F);
    float passing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light one layer of yarn lets through") USUAL(0.0F, 0.5F);
    float disorder PARAMETER(parameter_unit_radian, 0.0F, 1.5F, "Angle fibers of a bundle cross each other at, 0 for combed filament") USUAL(0.02F, 0.4F);
    float mottle PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of tone between bundles of fibers") USUAL(0.02F, 0.2F);
    float relief PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height of a bundle over its width") USUAL(0.05F, 0.3F);
    float clumping PARAMETER(parameter_unit_one, 0.0F, 0.95F, "How far fibers cling together, dyes blending evenly and the outline a haze at 0, both parting into tufts near 1") USUAL(0.5F, 0.9F);
    float tuft PARAMETER(parameter_unit_one, 1.0F, 100.0F, "Fibers side by side in a tuft that leaves the outline") USUAL(2.0F, 10.0F);
    float run PARAMETER(parameter_unit_one, 1.0F, 10000.0F, "Length a fiber or a tuft holds its course over, in its own widths") USUAL(20.0F, 200.0F);
    float roundness PARAMETER(parameter_unit_one, 0.05F, 1.0F, "How round a fiber shows between its neighbors, pressed filament low, a fiber alone 1") USUAL(0.3F, 0.8F);
#ifdef __METAL_VERSION__
    auto operator()(const Dual<2> across, const Dual<2> along, const Dual<2> breadth, const uint element) const -> Strand_texture;
#endif
} material_fiber;

#ifdef __METAL_VERSION__

struct Yarn_irregularity {
    static constexpr constant float steepness = 1.9097F;
    static constexpr constant float deviation = 0.51106F;

    float4 value;
    float4 slope;
    float4 bend;

    static auto drawn(const uint key, const float at, const int cells = 0) -> Yarn_irregularity {
        const float whole = metal::floor(at);
        const float local = at - whole;
        const auto draw = [&](const int corner) { return (2.0F * unit_draws(key, as_type<uint>(wrapped_index(int(whole) + corner, cells)), 0U, 1U) - 1.0F) / deviation; };
        const float4 first = draw(0);
        const float4 rise = draw(1) - first;
        const float rest = local * (1.0F - local);
        return {first + rise * smootherstep(local), rise * (30.0F * rest * rest), rise * (60.0F * rest * (1.0F - 2.0F * local))};
    }

    static auto along(struct material_yarn yarn, uint key, float length, float round = 0.0F) -> Yarn_irregularity;

    auto at(const Dual<2> distance, const uint lane) const -> Dual<2> { return distance.mapped(value[lane], slope[lane], bend[lane]); }

    auto girth(const struct material_yarn& yarn, Dual<2> distance) const -> Dual<2>;

    auto displacement(struct material_yarn yarn, float pitch, Dual<2> distance) const -> Dual<2>;
};

struct Fiber_cells {
    Dual<2> across;
    Dual<2> along;
    int2 count MEANING("Cells after which they come round, 0 where they never do");
};

struct Fiber_path {
    Dual<2> across;
    Dual<2> along;
    uint key;
    Dual<2> coherence = 1.0F;
    float2 round MEANING("Distances across and along the fibers after which their thread comes round to its start, 0 for one that never does") = 0.0F;

    auto cells(const Dual<2> breadth, const float length, const float lean = 0.0F) const -> Fiber_cells {
        constexpr float fewest = 8.0F;
        const float shift = (round.x + lean * round.y) / breadth.value;
        const float whole = metal::rint(shift);
        const float around = metal::abs(whole) < fewest ? 0.0F : whole;
        const Lattice_repeat run = Lattice_repeat::fitted(float2(round.y, 0.0F), float2(length));
        return {(across + lean * along) / breadth + safe_div(around - shift, round.y) * along, along / run.pitch.x, int2(int(metal::abs(around)), int(run.count.x))};
    }
};

struct Fiber_bundle {
    Dual<2> rise;
    float tone;
    float rank;
};

struct Fiber_course {
    Dual<2> rise;
    float tone;
    float dye;
    float drift;
    float variance;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OUTLINES]

static inline auto strand_width(const Dual<2> distance, const metal::float2x2 footprint) -> Dual<2> {
    const float2 span = distance.slope * footprint;
    return {metal::length(span), distance.curvature * (footprint * safe_normalize(span))};
}

static inline auto fiber_edge_radius(const float width) -> float { return metal::sqrt(1.0F - 8.0F / 9.0F * metal::saturate(width)); }

static inline auto fiber_edge_radius(const Dual<2> width) -> Dual<2> { return sqrt(1.0F - (8.0F / 9.0F) * saturate(width)); }

// --- [FIBERS]

static inline auto sample_resolved_fibers(const material_fiber fiber, const Fiber_path section, const Dual<2> width) -> Fiber_bundle {
    const float bend = fiber.disorder / Yarn_irregularity::steepness;
    const Dual<2> rim = fiber_edge_radius(max(2.0F * width, FLT_EPSILON));
    return fold(Steps<2U>(), Fiber_bundle{}, [&](const uint layer, const Fiber_bundle held) {
        const Fiber_cells cells = section.cells(fiber.diameter, fiber.run * fiber.diameter, fiber.disorder * (1.0F - 2.0F * float(layer)));
        const Yarn_irregularity sway = Yarn_irregularity::drawn(section.key + layer, cells.along.value, cells.count.y);
        const Dual<2> place = cells.across + bend * fiber.run * sway.at(cells.along, 0U);
        const float whole = metal::floor(place.value);
        const Dual<2> local = 2.0F * (place - whole) - 1.0F;
        const auto draw = [&](const float cell) { return unit_draws(section.key, as_type<uint>(wrapped_index(int(cell), cells.count.x)), layer, 5U).xyz; };
        const float3 here = draw(whole);
        const Dual<2> gap = 1.0F - abs(local);
        const Dual<2> blend = gap.value < width.value ? smoothstep(0.0F, 1.0F, 0.5F - 0.5F * gap / width) : Dual<2>();
        const float3 next = blend.value > 0.0F ? draw(whole + metal::sign(local.value)) : here;
        const Dual<2> dome = sqrt(1.0F - squared(local * rim));
        const Dual<2> rise = fiber.diameter * (0.5F * fiber.roundness * dome + mix(here.x, next.x, blend));
        const float2 color = metal::mix(here.yz, next.yz, blend.value);
        return rise.value > held.rise.value ? Fiber_bundle{rise, 2.0F * color.x - 1.0F, color.y} : held;
    });
}

static inline auto sample_fiber_bundles(const material_fiber fiber, const Fiber_path section, const Dual<2> tuft, const metal::float2x2 footprint, const float end_face) -> Fiber_course {
    constexpr uint neighbors = 7U;
    const Dual<2> pitch = fiber.diameter * tuft;
    const float run = fiber.diameter * fiber.run;
    const Dual<2> bend = min(0.5F, fiber.disorder * run / (pitch * Yarn_irregularity::steepness));
    const Fiber_cells cells = section.cells(pitch, run);
    const float first = metal::floor(cells.across.value) - float(neighbors / 2U);
    const Dual<2> height = fiber.relief * pitch;
    const Dual<2> spread = 0.5F * fiber.clumping / sqrt(tuft);
    const float2 cohesion = metal::sqrt(float2(1.0F - end_face, end_face));
    const auto at = placed(float2(0.0F), footprint);
    return fold(Steps<neighbors>(), Fiber_course{}, [&](const uint index, const Fiber_course held) {
        const float number = first + float(index);
        const uint4 key = pcg(uint4(section.key, as_type<uint>(wrapped_index(int(number), cells.count.x)), 0U, 6U));
        const float4 draw = unit_draws(key);
        const Yarn_irregularity curl = Yarn_irregularity::drawn(key.y, cells.along.value + draw.z, cells.count.y);
        const Dual<2> width = 0.5F + 0.5F * draw.x + 0.5F * spread * curl.at(cells.along, 2U);
        const Dual<2> center = number + 0.5F + 0.5F * (draw.y - 0.5F) + bend * curl.at(cells.along, 0U);
        const Dual<2> offset = (cells.across - center) / width;
        const auto traced = [&]() -> Fiber_course {
            const Dual<2> profile = at.averaged(Profile<Crease_profile>{Crease_profile{1.0F}}, offset);
            const float shade = M_SQRT1_2_F * (metal::sqrt(3.0F) * (2.0F * draw.w - 1.0F) + curl.value.y);
            const float dye = metal::dot(cohesion, float2(normal_quantile(unit_draws(pcg(key)).x), curl.value.w));
            const float drift = bend.value * pitch.value * curl.slope.x / run;
            return {held.rise + height * profile, held.tone + profile.value * shade, held.dye + profile.value * dye, held.drift + profile.value * drift, held.variance + profile.value * profile.value};
        };
        return metal::abs(offset.value) < 1.0F + 1.5F * metal::length(offset.slope * footprint) ? traced() : held;
    });
}

// --- [BUNDLES]

static inline auto sample_fiber_course(
    const material_fiber fiber, const Fiber_path fibers, const Dual<2> breadth, const Dual<2> tuft, const Dual<2> squeezed, const metal::float2x2 footprint, const float end_face) -> Fiber_course {
    constexpr uint most = 4U;
    constexpr float growth = 4.0F;
    const Dual<2> span = max(squeezed / tuft, strand_width(fibers.along, footprint) / (fiber.run * fiber.diameter));
    const Dual<2> seen = frequency_clamp(span / 1.5F);
    const Dual<2> gathered = fiber.clumping > 0.0F ? -expm1(metal::log(1.0F - fiber.clumping) * tuft) : Dual<2>();
    const Dual<2> distinct = gathered * seen;
    const Fiber_course courses = distinct.value > 0.0F ? sample_fiber_bundles(fiber, fibers, tuft, footprint, end_face) : Fiber_course{};
    const Dual<2> octaves = min(log(max(breadth / fiber.diameter, 1.0F)) / metal::log(growth), float(most));
    const float power_share = 1.0F / metal::max(octaves.value, 1.0F);
    const float share = power_share / (noise_deviation * noise_deviation);
    const Fiber_bundle broad = fold(Steps<most>(metal::ceil(octaves.value)), Fiber_bundle{}, [&](const uint octave, const Fiber_bundle held) {
        const float wide = metal::powr(growth, float(octave + 1U));
        const auto drawn = [&]() -> Fiber_bundle {
            const float lean = fiber.disorder * (1.0F - 2.0F * float(octave & 1U));
            const float size = wide * fiber.diameter;
            const Fiber_cells cells = fibers.cells(size, fiber.run * size, lean);
            const auto at = placed(float2(0.0F), footprint).moved({{{cells.across, cells.along}}}).tiled(cells.count);
            const Dual<2> noise = gradient_noise(fibers.key + octave)(at);
            const Dual<2> weight = saturate(octaves - float(octave)) * frequency_clamp(squeezed / (2.0F * wide));
            return {
                held.rise + fiber.relief * size * weight * noise,
                held.tone + metal::sqrt(share) * weight.value * noise.value,
                held.rank + weight.value * weight.value * (power_share - share * noise.variance)
            };
        };
        return squeezed.value < 2.0F * wide ? drawn() : held;
    });
    const float diffuse = 1.0F - distinct.value;
    const float slope = fiber.relief * gathered.value;
    const float power = Strand_section{}.whole().y * (2.0F * M_LN2_F) * slope * slope;
    const float rate = Yarn_irregularity::steepness / fiber.run;
    const float sway = metal::min(fiber.disorder, 0.5F * rate * tuft.value);
    const float swell = 0.25F * rate * fiber.clumping * metal::sqrt(tuft.value);
    const Dual<2> lost = hidden(fibers.across, power, seen.value) + hidden(fibers.along, power * (sway * sway + swell * swell / 3.0F), seen.value);
    return {
        mix(broad.rise, courses.rise, distinct) + lost,
        metal::mix(broad.tone, courses.tone, distinct.value),
        metal::mix(broad.tone, courses.dye, distinct.value),
        distinct.value * courses.drift,
        diffuse * diffuse * broad.rank + distinct.value * distinct.value * courses.variance
    };
}

inline auto material_fiber::operator()(const Dual<2> across, const Dual<2> along, const Dual<2> breadth, const uint element) const -> Strand_texture {
    const auto resolved = [&]() -> Strand_texture {
        const Fiber_path path{across, along, element};
        const Dual<2> count = min(tuft, max(1.0F, breadth / diameter));
        const metal::float2x2 pixel(1.0F);
        const Dual<2> width = strand_width(across, pixel) / diameter;
        const Fiber_course course = sample_fiber_course(*this, path, breadth, count, width, pixel, 0.0F);
        const Dual<2> seen = frequency_clamp(max(width, strand_width(along, pixel) / (diameter * run)));
        const Fiber_bundle fine = seen.value > 0.0F ? sample_resolved_fibers(*this, path, width) : Fiber_bundle{};
        const Dual<2> rise = course.rise + seen * fine.rise;
        const auto lost = rise.slope_covariance;
        const float power = course.variance + seen.value * seen.value / 3.0F;
        const float tone = mottle * (course.tone + seen.value * fine.tone - 0.5F * mottle * power);
        return {rise, float3(lost[0].x, lost[1].y, lost[0].y), tone, course.drift};
    };
    return diameter * run > 0.0F ? resolved() : Strand_texture{};
}

#endif
