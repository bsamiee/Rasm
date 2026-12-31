#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/fibers/strands.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/fields/field.h"

#include "fibers.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(form) material_hair_section {
    packed_float3 color COLOR("Color of this length of a hair, linear Rec.709");
    float end PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Place along the hair where the next color takes over, the last one running on to the tip");
} material_hair_section;

ROWS(material_hair_section);

typedef struct SUBJECT(color) material_hair_color {
    material_hair_section_rows sections MEANING("Colors along a hair from root to tip, white where none is named");
    float softness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Length over which one color gives way to the next, over the length of the hair") USUAL(0.03F, 0.3F);
    packed_float3 white COLOR("Color of a hair that grew without pigment, linear Rec.709");
    float grizzle PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the hairs that grew without pigment, as in a silver fox or a roan horse");
    float shade PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of tone between hairs") USUAL(0.05F, 0.4F);
#ifdef __METAL_VERSION__
    auto operator()(float place, float stretch, uint hair, float seen) const -> float3;
#endif
} material_hair_color;

typedef struct ROLE(finish, 0.05F) SUBJECT(form) material_hairs {
    material_strands strands
        MEANING("Loose hairs, by length, width, curl and number. A pitch sets them side by side along the edge of the piece, as threads fray there, and none strews them over its face");
    material_fiber fiber;
    float shorn PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its length that shears took off a hair, its root colors staying");
    material_hair_color color;
    float paling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that color against the color of what the hairs lie on");
    float lift PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Height the farthest loose hair stands at") USUAL(0.0F, 0.002F);
    float fuzz PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the ground under hairs too fine to see one by one") USUAL(0.0F, 0.4F);
    float lie PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How flat those hairs lie, upright at 0") USUAL(0.3F, 0.8F);
#ifdef __METAL_VERSION__
    MEANING("Chance of a hair at its middle for a single hair, at the sample for hairs too fine to see apart") template <uint Visits = material_strand_visits, typename Rooted = struct Rooted_anywhere>
    auto brushed(const Surface_state& held, const Dual<2> opacity, const Rooted rooted = {}) const -> struct Cloth_layer;

    MEANING("Hairs that stand out from the edge of a piece, a pitch apart, their density the share of places along it that hold one. The air past the edge shows them alone") auto fringed(
        const Surface_state& held) const -> Surface_state;
#endif
    STAGE
} material_hairs;

typedef struct ROLE(wear, 0.05F) SUBJECT(age) material_pilling {
    material_marks pills MEANING("Lumps rubbed fibers wound themselves into, their depth below 0, crowded where the cloth is rubbed most");
    float fiber PARAMETER(parameter_unit_meter, 0.000001F, 0.001F, "Diameter of the fibers wound into it");
    float pale PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the dye a pill lost");
    STAGE
} material_pilling;

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Rooted_anywhere {
    auto operator()(const float2) const -> float { return 1.0F; }
};

template <typename Rooted>
struct Rooted_fiber {
    material_fiber fiber;
    Rooted rooted;
    float2 place MEANING("Of the sample on the stock, in meters");
    metal::float2x2 inverse MEANING("Takes a slope to the right and down of the raster to one over a meter of that stock");

    auto operator()(const Dual<2> across, const Dual<2> along, const Dual<2> breadth, const uint key) const -> Strand_texture { return fiber(across, along, breadth, key); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ROOTS]

template <typename Rooted>
static inline auto strand_share(const thread Rooted_fiber<Rooted>& finish) -> float {
    return finish.rooted(finish.place);
}

template <typename Rooted>
static inline auto strand_rooted(const thread Rooted_fiber<Rooted>& finish, const Dual<2> along, const Dual<2> across, const uint key) -> bool {
    return unit_draws(key, 15U).x < finish.rooted(finish.place - finish.inverse * (along.value * along.slope + across.value * across.slope));
}

// --- [COLOR]

inline auto material_hair_color::operator()(const float place, const float stretch, const uint hair, const float seen) const -> float3 {
    constexpr float widening = 1.5F;

    struct Walk {
        float3 color;
        material_hair_section last;
    };

    const float width = metal::max(metal::length(float2(softness, widening * stretch)), FLT_EPSILON);
    const auto dyed = [&] {
        const material_hair_section root = sections.first[0];
        return fold(Steps<field_rows_limit>(sections.count - 1U), Walk{float3(root.color), root}, [&](const uint index, const Walk held) {
            const material_hair_section next = sections.first[index + 1U];
            const float reached = metal::smoothstep(-0.5F, 0.5F, (place - held.last.end) / width);
            return Walk{held.color + (float3(next.color) - float3(held.last.color)) * reached, next};
        }).color;
    };
    const float4 draw = unit_draws(hair, 0U, 0U, 1U);
    const float bleached = metal::mix(grizzle, float(draw.y < grizzle), seen);
    const float tone = seen * shade > 0.0F ? metal::mix(1.0F, lognormal(shade, normal_quantile(draw.x)), seen) : 1.0F;
    return metal::mix(sections.count > 0U ? dyed() : float3(1.0F), float3(white), bleached) * tone;
}

// --- [HAIRS]

template <uint Visits, typename Rooted>
[[gnu::always_inline]] inline auto material_hairs::brushed(const Surface_state& held, const Dual<2> opacity, const Rooted rooted) const -> Cloth_layer {
    return by_reference([&]() __attribute__((always_inline)) -> Cloth_layer {
        const float kept = 1.0F - shorn;
        const float3 ground = held.surface.base.rgb;
        const auto loose = [&]() __attribute__((always_inline)) -> Cloth_layer {
            const material_strands cut = with<&material_strands::length>(strands, strands.length * kept);
            const metal::float2x2 inverse = metal::transpose(inverted(held.stock.plane_jacobian()));
            const Dual<2> leaned = held.fold.leaned(lift * (1.0F - lie));
            const Dual<2> away = held.fold.away.field();
            const float2 outward = metal::copysign(1.0F, away.value) * safe_normalize(inverse * away.slope);
            const Surface_location at = leaned.value != 0.0F ? held.stock.moved(float3(-outward, 0.0F), leaned) : held.stock;
            const Dual<2> bare = leaned.value > 0.0F ? shape_coverage(leaned - abs(away)) : Dual<2>();
            const Strand_sample strewn = cut.sampled<Visits>(straight_guide(at, 0.0F, held.period), Rooted_fiber<Rooted>{fiber, rooted, at.point.xy, inverse});
            const Strand_sample sample =
                bare.value > 0.0F ? with<&Strand_sample::clear, &Strand_sample::edge>(strewn, metal::mix(strewn.clear, 1.0F, bare.value), strewn.edge * (1.0F - bare.value)) : strewn;
            const float seen = sample.order > 0.0F ? frequency_clamp(held.stock.footprint() / cut.width) : 0.0F;
            const float3 tint = metal::mix(ground, color((0.5F + 0.5F * sample.run.value) * kept, (1.0F - seen) * kept, sample.element, seen), paling);
            const Dual<2> rise = lift * (1.0F - lie) * sample.loft;
            const auto laid = laid_fibers(held, with<&Strand_sample::height>(sample, sample.height + rise), fiber, tint, sample.direction(held.stock), 1.0F - fiber_horizon(rise.value, cut.length));
            return {laid, mix(opacity, 1.0F, sample.area())};
        };
        const Cloth_layer layer = kept > 0.0F && strands.active() ? loose() : Cloth_layer{held, opacity};
        const Surface_state covered = layer.state;
        const float fine_share = fuzz > 0.0F ? fuzz * rooted(held.stock.point.xy) : 0.0F;
        const auto fine = [&]() __attribute__((always_inline)) {
            const float inherited = (1.0F - fine_share) * covered.surface.fuzz.a;
            const float share = fine_share / (inherited + fine_share);
            const float3 dyed = metal::mix(covered.surface.fuzz.rgb, metal::mix(ground, color(0.5F * kept, kept, 0U, 0.0F), paling), share);
            const float roughness = metal::mix(covered.surface.fuzz_roughness, lie, share);
            return covered.with<&Surface_state::surface>(
                with<&shading_surface_properties::fuzz, &shading_surface_properties::fuzz_roughness>(covered.surface, float4(dyed, inherited + fine_share), roughness));
        };
        return {fine_share > 0.0F ? fine() : covered, layer.opacity};
    });
}

[[gnu::always_inline]] inline auto material_hairs::fringed(const Surface_state& held) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        constexpr float seated = 0.1F;
        const Surface_location at = held.stock;
        const material_strands cut = with<&material_strands::length, &material_strands::length_spread>(strands, strands.length * (1.0F - shorn), 0.0F);
        const float2 rate = held.edge.pulled_back(inverted(at.plane_jacobian())).slope;
        const float2 out = safe_normalize(rate);
        const float2 aside(-out.y, out.x);
        const float steep = metal::length(rate);
        const Dual<2> beyond = held.edge * safe_div(1.0F, steep);
        const float longest = cut.length * metal::exp2(strands.length_spread);
        const float turned = metal::sin(metal::min(metal::abs(strands.orientation) + strands.orientation_spread, M_PI_2_F));
        const float reach = metal::max(1.25F * longest * turned, strands.pitch);
        const auto standing = [&]() __attribute__((always_inline)) {
            const Boolean_model law{.share = M_PI_F * reach / strands.pitch, .size = 2.0F * reach};
            const float far = 1.0F - metal::min(strands.density * strands.width / strands.pitch, 1.0F) * metal::saturate(1.0F - beyond.value / longest) * shape_coverage(-beyond).value;
            const auto grown = [&](const Strand_sample before, const Boolean_element<2> site) __attribute__((always_inline)) {
                const float2 apart = site.local.value() * site.radius;
                const float length = cut.length * metal::exp2(strands.length_spread * triangular_quantile(site.draw.y));
                const Strand_guide path{beyond - (0.5F - seated) * length, Dual<2>(metal::dot(apart, aside), at.differential(float3(aside, 0.0F))), false};
                const bool rooted = site.draw.x < strands.density && 2.0F * metal::abs(metal::dot(apart, out)) < site.radius;
                return rooted ? before + with<&material_strands::length>(cut, length).placed(path, site.words.x, 1.0F, fiber) : before;
            };
            const auto seen = [&](const Strand_sample, const Strand_sample drawn, const Boolean_level level) __attribute__((always_inline)) {
                return with<&Strand_sample::clear, &Strand_sample::edge>(drawn, metal::mix(far, drawn.clear, level.seen), drawn.edge * level.seen);
            };
            const Strand_sample sample = boolean_fold<2>(law, at.shifted(float3(-out * beyond.value, 0.0F)), branch(strands.seed, 1U), Strand_sample{}, grown, seen);
            const float3 tint = metal::mix(held.surface.base.rgb, color(metal::saturate(beyond.value / longest), 0.0F, sample.element, 1.0F), paling);
            return sample.coverage() > 0.0F ? laid_fibers(held, sample, fiber, tint, out * raster_plane(at), 1.0F) : held;
        };
        return cut.active() && strands.pitch * steep > 0.0F && beyond.value < longest + at.footprint() && beyond.value > -longest ? standing() : held;
    });
}

[[gnu::always_inline]] inline auto material_hairs::operator()(const Surface_state held) const -> Surface_state {
    return strands.pitch > 0.0F ? fringed(held) : brushed(held, held.surface.opacity).state;
}

// --- [PILLS]

[[gnu::always_inline]] inline auto material_pilling::operator()(const Surface_state held) const -> Surface_state {
    constexpr float strands = 3.0F;
    constexpr float relief = 0.3F;
    const auto rolled = [&]() __attribute__((always_inline)) {
        const Surface_location at = held.stock;
        const Impression lumps = pills.landed(at);
        const Dual<2> wound = undulation(at, float3(strands * fiber), branch(pills.seed, 72U)) * relief;
        const float left = metal::mix(1.0F, (1.0F - pale) * metal::exp(-wound.value), lumps.pressed.value);
        return redyed(held, [&](const Band_spectrum own) { return own * left; }).raised(lumps.rise * (1.0F + wound * metal::abs(pills.depth)));
    };
    return pills.active() ? rolled() : held;
}

#endif
