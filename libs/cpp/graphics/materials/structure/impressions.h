#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/numerics/dual.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_outline_parts = 8 };

#ifdef __METAL_VERSION__
constexpr constant float softest_ground = 1.0e4F;
constexpr constant float hardness_growth = 30.0F;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_outline_part {
    packed_float2 near PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Middle of its near end, to the right and ahead of the middle of the outline, over the length of the outline");
    packed_float2 far PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Middle of its far end");
    float breadth PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Breadth at the near end over that length, 0 for no part");
    float taper PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Breadth at the far end over the near one, 0 for a point");
    float load PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Depth it presses over the depth of the part that presses deepest");
    uint32_t reserved;
} material_outline_part;

static_assert(sizeof(material_outline_part) == 32U);

typedef struct material_outline {
    material_outline_part parts MEANING("Rounded bars that make up the outline, as heel, arch and ball, two claws, or a pad and four toes")[material_outline_parts];
    float joining PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Distance over which two parts run together, over the length of the outline") USUAL(0.0F, 0.15F);
    float crown PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Depth lost toward the rim, 0 for a flat face and 1 for a round one") USUAL(0.0F, 1.0F);
#ifdef __METAL_VERSION__
    auto operator()(const Dual_vector<2, 2>& place, const float size) const -> struct Outline_sample;

    auto measured(const float size) const -> struct Outline_measure;
#endif
} material_outline;

typedef struct material_tread {
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Distance between the bars that press, 0 for a plain face") USUAL(0.01F, 0.2F);
    float height PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height the ground keeps in the gaps between them") USUAL(0.001F, 0.04F);
    float land PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the face that presses") USUAL(0.25F, 0.7F);
    float lean PARAMETER(parameter_unit_radian, 0.0F, 1.4F, "Turn of a bar from straight across, both halves trailing from the middle") USUAL(0.0F, 0.8F);
    float stagger PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shift of one half against the other over the distance between bars");
    float groove PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Distance between grooves that run along the face, 0 for none") USUAL(0.01F, 0.06F);
#ifdef __METAL_VERSION__
    auto operator()(const Dual<2>& along, const Dual<2>& across) const -> Dual<2>;
#endif
} material_tread;

typedef struct material_bearing {
    float pressure PARAMETER(parameter_unit_pascal, 0.0F, 1.0e9F, "Pressure that sinks a foot one centimeter into the ground while loose and dry, 0 for ground nothing marks")
        USUAL(5000.0F, 2000000.0F);
    float stiffening PARAMETER(parameter_unit_one, 0.05F, 4.0F, "Exponent of pressure against depth, near 1 for dry sand and near 0.2 for wet clay that keeps giving") USUAL(0.2F, 1.2F);
    float softening PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Fall of the logarithm of that pressure as water fills the pores") USUAL(0.0F, 6.0F);
    float packing PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Rise of the logarithm of that pressure once traffic packed the ground") USUAL(0.0F, 3.0F);
    float firm PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Depth down to a firm base nothing sinks into, 0 for none") USUAL(0.02F, 0.3F);
    float repose PARAMETER(parameter_unit_radian, 0.0F, 1.4F, "Steepest slope loose dry grains rest at") USUAL(0.52F, 0.79F);
    float standing PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Height of an upright wall the ground holds at its best moisture") USUAL(0.0F, 1.0F);
    float binding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that height it holds once dry, 0 for clean sand and 1 for clay");
    float heave PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pressed volume that rises beside a mark, the rest packing under it") USUAL(0.0F, 0.6F);
    float crumb PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Size of the crumbs an edge breaks into") USUAL(0.0F, 0.01F);
#ifdef __METAL_VERSION__
    auto under(const float load, const float breadth, const Dual<2>& moisture, const Dual<2>& packed) const -> struct Impression_section;

    auto hardness(const Dual<2>& moisture, const Dual<2>& packed) const -> Dual<2>;

    static auto met(const Dual<2>& hardness, const Dual<2>& moisture) -> struct material_bearing;

    auto closed(const Dual<2>& packed) const -> Dual<2>;
#endif
} material_bearing;

#ifdef __METAL_VERSION__

struct Impression {
    Dual<2> rise MEANING("Height over the untouched face, averaged over the pressed part and the rest");
    Dual<2> pressed MEANING("Share of the area pressed");

    auto joined(const Impression& next, const float ridge = 0.0F) const -> Impression {
        const Dual<2> first = rise * next.pressed;
        const Dual<2> second = next.rise * pressed;
        const float width = ridge * pressed.value * next.pressed.value;
        const float side = first.value > 0.0F && second.value > 0.0F ? 1.0F : -1.0F;
        const auto rounded = [&] {
            const Dual<2> share = saturate(0.5F + (second - first) * (0.5F * side / width)).without_unresolved_variance();
            return mix(first, second, share) + share * (1.0F - share) * (side * width);
        };
        const auto farther = [&] { return side > 0.0F ? max(first, second) : min(first, second); };
        const Dual<2> shared = metal::abs(first.value - second.value) < width ? rounded() : farther();
        return {rise * (1.0F - next.pressed) + next.rise * (1.0F - pressed) + shared, pressed + next.pressed * (1.0F - pressed)};
    }
};

struct Outline_sample {
    Dual<2> edge;
    Dual<2> load;
    Dual<2> radius;

    auto joined(const Outline_sample& next, const float reach) const -> Outline_sample {
        const auto run_together = [&] {
            const Dual<2> share = saturate(0.5F + 0.5F * (edge - next.edge) / reach);
            return Outline_sample{mix(edge, next.edge, share) - share * (1.0F - share) * reach, mix(load, next.load, share), mix(radius, next.radius, share)};
        };
        const auto nearer = [&] { return next.edge.value < edge.value ? next : *this; };
        return metal::abs(edge.value - next.edge.value) < reach ? run_together() : nearer();
    }
};

struct Outline_measure {
    float area;
    float girth;
    float reach;
};

struct Impression_section {
    Dual<2> depth;
    Dual<2> wall;
    Dual<2> rim = 0.0F;
    float spill = 1.0F;

    auto reach() const -> float { return safe_div(-metal::log(unseen_energy) * rim.value, spill); }

    template <typename Floor>
    auto over(const Dual<2>& edge, const Floor floor) const -> Impression {
        const Dual<2> inside = coverage(edge);
        const auto sunk = [&] {
            const float side = depth.value < 0.0F ? 1.0F : -1.0F;
            const Dual<2> bottom = floor(abs(depth)) - abs(depth);
            const Dual<2> face = edge * wall + rim;
            return side * -mix(bottom, face, coverage(bottom - face));
        };
        const auto pushed = [&] { return exp(max(edge, 0.0F) * (-spill) / rim) * rim; };
        const Dual<2> beside = inside.value < 1.0F && rim.value * spill > 0.0F ? pushed() : Dual<2>();
        return {inside.value > 0.0F ? mix(beside, sunk(), inside) : beside, inside};
    }

    auto mean(const Outline_measure outline) const -> float2 {
        const float level = metal::abs(depth.value);
        const float wound = metal::copysign(1.0F, -depth.value);
        const float taken = metal::max(level * outline.area - safe_div(0.5F * outline.girth * level * level, wall.value), 0.0F);
        const float thrown = safe_div(outline.girth * rim.value * rim.value, spill);
        const float walls = (level + rim.value) * metal::min(wall.value, safe_div(1.0F, wall.value));
        return safe_div(float2(wound * taken + thrown, outline.girth * (walls + 0.5F * spill * rim.value)), float2(outline.area));
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OUTLINE]

inline auto material_outline::operator()(const Dual_vector<2, 2>& place, const float size) const -> Outline_sample {
    const auto barred = [&](const material_outline_part part) {
        const float2 start = float2(part.near) * size;
        const float2 run = float2(part.far) * size - start;
        const float square = metal::length_squared(run);
        const auto from = place - start;
        const Dual<2> along = square > 0.0F ? saturate(dot(from, run) / square) : Dual<2>();
        const Dual<2> radius = (along * (part.taper - 1.0F) + 1.0F) * (0.5F * part.breadth * size);
        return Outline_sample{length(from[0] - along * run.x, from[1] - along * run.y) - radius, part.load, radius};
    };
    return fold(Steps<material_outline_parts>(), Outline_sample{INFINITY, 0.0F, 0.0F}, [&](const uint index, const Outline_sample held) {
        return parts[index].breadth > 0.0F ? held.joined(barred(parts[index]), joining * size) : held;
    });
}

inline auto material_outline::measured(const float size) const -> Outline_measure {
    const Outline_measure whole = fold(Steps<material_outline_parts>(), Outline_measure{}, [&](const uint index, const Outline_measure held) {
        const material_outline_part part = parts[index];
        const float2 radii = 0.5F * part.breadth * float2(1.0F, part.taper);
        const float run = metal::distance(float2(part.near), float2(part.far));
        const float farthest = metal::max(metal::length(float2(part.near)) + radii.x, metal::length(float2(part.far)) + radii.y);
        const auto added = [&] {
            return Outline_measure{
                held.area + 0.5F * M_PI_F * metal::length_squared(radii) + run * (radii.x + radii.y), held.girth + M_PI_F * (radii.x + radii.y) + 2.0F * run, metal::max(held.reach, farthest)
            };
        };
        return part.breadth > 0.0F ? added() : held;
    });
    return {whole.area * size * size, whole.girth * size, whole.reach * size};
}

// --- [TREAD]

inline auto material_tread::operator()(const Dual<2>& along, const Dual<2>& across) const -> Dual<2> {
    constexpr float flank = 0.12F;
    const Place<2, 2, true> face{.pixel = metal::float2x2(1.0F)};
    const auto gapped = [&](const Dual<2>& phase, const float open) {
        const float ramp = metal::min(flank, 0.5F * open);
        return face.averaged(wave_form(ramp, open - 2.0F * ramp, ramp), phase - metal::floor(phase.value));
    };
    const auto barred = [&] {
        const Dual<2> trailing = (along + abs(across) * metal::tan(lean)) / pitch;
        const Dual<2> even = gapped(trailing, 1.0F - land);
        return stagger > 0.0F ? mix(gapped(trailing + stagger, 1.0F - land), even, coverage(across)) : even;
    };
    const Dual<2> gaps = pitch > 0.0F ? barred() : Dual<2>();
    const Dual<2> grooves = groove > 0.0F ? gapped(across / groove, 0.5F * (1.0F - land)) : Dual<2>();
    return height * max(gaps, grooves);
}

// --- [GROUND_STRENGTH]

inline auto material_bearing::under(const float load, const float breadth, const Dual<2>& moisture, const Dual<2>& packed) const -> Impression_section {
    constexpr float reference = 0.01F;
    constexpr float extreme = 16.0F;
    constexpr float steepest = 20.0F;
    const float friction = metal::tan(repose);
    const auto sunk = [&] {
        const Dual<2> excess = (moisture * softening - packed * packing + metal::log(load / pressure)) / stiffening;
        const Dual<2> free = reference * exp(max(min(excess, extreme), -extreme));
        return firm > 0.0F ? free / (1.0F + free / firm) : free;
    };
    const Dual<2> depth = load * pressure * stiffening > 0.0F ? sunk() : Dual<2>();
    const auto formed = [&] {
        const Dual<2> held = standing * saturate(1.0F - moisture) * mix(4.0F * moisture, 1.0F, binding);
        const float share = 0.5F * heave * breadth * friction;
        return Impression_section{depth, min(friction + held / depth, steepest), share > 0.0F ? depth * sqrt(share / (share + depth)) : Dual<2>(), friction};
    };
    return depth.value > 0.0F ? formed() : Impression_section{0.0F, 1.0F};
}

inline auto material_bearing::hardness(const Dual<2>& moisture, const Dual<2>& packed) const -> Dual<2> {
    return saturate((metal::log(metal::max(pressure, softest_ground) / softest_ground) + packed * packing - moisture * softening) / hardness_growth);
}

inline auto material_bearing::met(const Dual<2>& hardness, const Dual<2>& moisture) -> material_bearing {
    constexpr float firm_earth = 0.15F;
    const float bound = metal::saturate(hardness.value / firm_earth + moisture.value);
    return {
        .pressure = softest_ground * metal::exp(hardness_growth * hardness.value),
        .stiffening = metal::mix(1.1F, 0.5F, bound),
        .packing = 1.0F,
        .repose = 0.6F,
        .standing = 0.5F * bound,
        .binding = bound,
        .heave = 0.35F * moisture.value,
        .crumb = 0.004F * bound * (1.0F - moisture.value)
    };
}

inline auto material_bearing::closed(const Dual<2>& packed) const -> Dual<2> {
    constexpr float stiffer = 10.0F;
    return 1.0F - packed * (1.0F - metal::exp(-packing / stiffer));
}

#endif
