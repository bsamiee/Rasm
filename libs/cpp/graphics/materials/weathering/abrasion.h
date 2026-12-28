#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/tool_marks.h"
#include "graphics/shading/fields/rows.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_abrasive {
    material_tool_marks tool MEANING("Stone, pad, brush, blast, water, acid, foot or wheel. Water and acid state no grit and bare each mineral as it broke");
    float tearing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the borders between grains it tears open, half as deep as its grit is wide") USUAL(0.0F, 0.3F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the broken skin in its scratches, a mirror staying between scratches too shallow to scatter light") USUAL(0.3F, 0.7F);
    float whitening PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth of a mark whose crushed floor scatters as much light again as the sound matter, 0 for one that crushes none")
        USUAL(0.00001F, 0.0005F);
} material_abrasive;

ROWS(material_abrasive);

typedef struct ROLE(wear, 0.5F) material_abrasion {
    material_abrasive_rows passes MEANING("Grinding stones, pads, brushes, blasts, acid, feet and wheels in the order they met the face");
    float load PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Share of every pass this place took, as a stroke, a picture or a path of traffic drives it") USUAL(0.0F, 2.0F);
    float years PARAMETER(
        parameter_unit_year, 0.0F, 100000.0F, "Years it went on for, each taking the depths of the passes and none before the face was laid, so a repair stays sharp. 0 for work done once")
        USUAL(0.0F, 200.0F);
    uint32_t seed SEED("Draw of the load, the scratches and the torn borders");
    uint32_t reserved;
#ifdef __METAL_VERSION__
    auto met(const Surface_state held) const -> struct Tool_contact;

    auto worked(const Surface_state held, const struct Tool_contact met) const -> struct Abraded;

    auto finished(const Surface_state held, const struct Abraded own) const -> Surface_state;
#endif
    WEAR
} material_abrasion;

typedef struct ROLE(wear, 0.1F) material_scratches {
    material_strands strokes;
    material_lay lay MEANING("Way the strokes run over the face");
    packed_float3 splinters COLOR("Color of crushed matter left in a stroke, linear Rec.709");
    float filling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the stroke that matter fills");
    float reference PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "Hardness of the matter their depth is stated for, Mohs over 10, softer matter scored deeper and harder less, 0 for strokes alike in everything")
        USUAL(0.0F, 0.7F);
#ifdef __METAL_VERSION__
    auto cut(const Surface_state held) const -> struct Strand_contact;
#endif
    WEAR
} material_scratches;

static_assert(sizeof(material_abrasion) == 32U && alignof(material_abrasion) == 8U);

#ifdef __METAL_VERSION__

#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/gaussian_field.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"

struct Abraded {
    Worked_relief relief MEANING("Face the tools leave, without the scratches that can be told apart"){};
    Dual<2> loss MEANING("Meters taken from this matter");
    float renewed MEANING("Share of the face whose finish is now that of the tools") = 0.0F;
    float scattered MEANING("Share whose highlight broken skin spreads") = 0.0F;
    float crushed MEANING("Light the crushed skin scatters over that of the sound matter") = 0.0F;
    float roughness MEANING("Roughness of the broken skin") = 0.5F;
    float scratch MEANING("Meters the deepest scratches left standing reach down") = 0.0F;
    uint scratcher MEANING("Place in the list of the tool that cut them") = 0U;
    float2 splinter MEANING("Width in meters of the splinters torn at a border, and the share of the borders that lost them") = 0.0F;

    auto after(const material_abrasive pass, const Tool_contact contact, const Dual<2> load, const Surface_state held, const uint field, const uint place) const -> Abraded;

    auto finished(const metal_surface_properties surface, const Scratched_face cut = {}, const Surface_location at = {}) const -> metal_surface_properties;
};

struct Splintered_border {
    float radius;

    auto feature() const -> float { return 1.0F; }

    auto integral(const float x) const -> float4 {
        const float level = metal::saturate(x);
        const float depth = metal::min(level, radius);
        const float cut = depth / radius;
        const float past = level - depth;
        const float loss = depth * cut * (1.0F - cut / 3.0F) + past;
        const float mean = depth * depth * cut * ((4.0F - cut) / 12.0F) + past * (loss - 0.5F * past);
        const float power = depth * depth * depth * cut * ((5.0F - cut) / 60.0F) + past * (mean - 0.5F * past * (loss - past / 3.0F));
        const float full = metal::max(x - 1.0F, 0.0F);
        return float4(mean + full * loss, 2.0F * (power + full * mean), loss, x < 1.0F ? cut * (2.0F - cut) : 0.0F);
    }

    auto steepness(const float x) const -> float { return integral(x).z; }

    auto bend(const float x) const -> float { return x > 0.0F && x < 1.0F ? 2.0F * metal::saturate(1.0F - x / radius) / radius : 0.0F; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [BORDERS]

static inline auto splintered(const Dual<2> edge, const Dual<2> depth) -> Dual<2> {
    const Dual<2> distance = abs(edge);
    const Dual<2> span = length(gradient(edge.without_unresolved_variance()));
    const Dual<2> near = distance - 0.5F * span;
    const Dual<2> far = distance + 0.5F * span;
    const auto crossed = [&] {
        const Dual<2> start = max(near, 0.0F);
        const Dual<2> front = min(depth, far) - start;
        const Dual<2> back = min(depth, max(-near, 0.0F));
        const Dual<2> first = depth - start - 0.5F * front;
        const Dual<2> second = depth - 0.5F * back;
        const Dual<2> mean = (first * front + second * back) / span;
        const float2 widths(front.value, back.value);
        const float2 levels(first.value, second.value);
        const float2 share = widths / span.value;
        const float cut = metal::saturate(share.x + share.y);
        const float power = metal::dot(share, levels * levels + widths * widths / 12.0F);
        const float2 direction = metal::copysign(1.0F, edge.value) * edge.slope;
        const auto moment = [](const float2 slope, const float weight) { return Dual<2>::outer(slope, slope * weight); };
        const auto slopes = (depth.slope_covariance + edge.slope_covariance) * cut + moment(direction, 4.0F * share.x * share.y) + moment(depth.slope - direction, share.x * (1.0F - cut))
                            + moment(depth.slope + direction, share.y * (1.0F - cut));
        return Dual<2>{mean.value, mean.slope, mean.curvature, metal::fdim(power, mean.value * mean.value) + cut * (depth.variance + edge.variance), slopes};
    };
    const auto flank = [&] { return with<&Dual<2>::variance>(depth - distance, depth.variance + edge.variance + span.value * span.value / 12.0F); };
    return near.value >= depth.value ? Dual<2>() : near.value >= 0.0F && far.value <= depth.value ? flank() : crossed();
}

// --- [PASSES]

[[gnu::always_inline]] inline auto Abraded::after(const material_abrasive pass, const Tool_contact contact, const Dual<2> load, const Surface_state held, const uint field, const uint place) const
    -> Abraded {
    constexpr float dissolved = 1.0e-5F;
    constexpr float finer_relief = 7.15e-5F;
    constexpr float phase = 1.6156e7F;

    const material_tool_marks tool = pass.tool;
    const Tool_contact met = with<&Tool_contact::relief>(contact, relief);
    const Tool_reach reach = tool.reached(met, tool.path(held.site, field, held.period), load, held.site);
    const Dual<2> cut = (relief.height - reach.face()).without_unresolved_variance();
    const float depth = safe_div(cut.value, reach.plane.reached);
    const float scoring = -tool.grit.scored().depth;
    const bool gritty = tool.grit.mesh > 0.0F || scoring > 0.0F;
    const float scratched = gritty ? scoring * reach.sinking.value : dissolved;
    const float kept = metal::saturate(1.0F - safe_div(depth, scratch, INFINITY));
    const float made = tool.share * reach.plane.reached * (1.0F - kept * kept) * -expm1(-safe_div(depth, scratched, INFINITY));
    const float spread = phase * finer_relief * metal::sqrt(scratched);
    const float scattering = gritty ? -expm1(-spread * spread) : 1.0F;
    const float matte = metal::mix(scattered, scattering, made);

    const float remaining = metal::max(scratch - cut.value * tool.share, 0.0F);
    const bool deepest = scratched * made >= remaining;
    const float2 torn(metal::max(splinter.x - cut.value * tool.share, 0.0F), splinter.y);
    const float2 tearing(0.5F * grain_width(tool.grit.mesh), pass.tearing);
    return {
        .relief = tool.left(met, reach, reach.face() + reach.burr),
        .loss = loss + cut * tool.share,
        .renewed = metal::mix(renewed, 1.0F, made),
        .scattered = matte,
        .crushed = metal::mix(crushed, safe_div(gritty ? scratched : tool.ridge(), pass.whitening), made),
        .roughness = mixed_roughness(roughness, pass.roughness, safe_div(scattering * made, matte)),
        .scratch = deepest ? scratched * made : remaining,
        .scratcher = deepest ? place : scratcher,
        .splinter = tearing.y > 0.0F && tearing.x >= torn.x ? tearing : torn
    };
}

[[gnu::always_inline]] inline auto material_abrasion::worked(const Surface_state held, const Tool_contact met) const -> Abraded {
    constexpr float run = 6.0F;
    const Dual<2> whole = load * (years > 0.0F ? metal::min(years, held.age) : 1.0F);
    const Abraded cut = fold(Steps<field_rows_limit>(passes.count), Abraded{.relief = met.relief}, [&](const uint index, const Abraded& before) {
        const material_abrasive pass = passes.first[index];
        return pass.tool.share * pass.tool.depth() * whole.value > 0.0F ? before.after(pass, met, whole, held, branch(seed, index), index) : before;
    });
    const float width = cut.splinter.x;
    const float share = cut.splinter.y;
    const auto torn = [&] {
        const bool strewn = share < 1.0F;
        const Dual<2> field = strewn ? undulation(held.stock, run * width, branch(seed, passes.count)) + normal_quantile(share) : Dual<2>(1.0F);
        const Dual<2> opening = strewn ? ramp_form().averaged(field) : field;
        const Dual<2> depth = opening.value <= 0.0F ? Dual<2>() : met.distinct ? splintered(met.edge / width, opening) : Profile<Splintered_border>{{0.5F * met.breadth / width}}.averaged(field);
        return with<&Abraded::relief, &Abraded::loss, &Abraded::renewed, &Abraded::scattered>(cut,
            with<&Worked_relief::height>(cut.relief, cut.relief.height - depth * width),
            cut.loss + depth * width,
            metal::mix(cut.renewed, 1.0F, depth.value),
            metal::mix(cut.scattered, 1.0F, depth.value));
    };
    return width * share > 0.0F && met.edge.value > -FLT_MAX ? torn() : cut;
}

// --- [FINISH]

[[gnu::always_inline]] inline auto Abraded::finished(const metal_surface_properties surface, const Scratched_face cut, const Surface_location at) const -> metal_surface_properties {
    constexpr float mirrorless = 0.99F;
    const auto worked = [&] {
        const Dual<2> tilted = metric_relief(at, cut.relief);
        const float unseen = tilted.slope_variance();
        const float crossed = (1.0F - cut.untouched.value) * safe_div(unseen, unseen + metal::length_squared(tilted.slope));
        const float matte = metal::saturate(scattered / renewed);
        const float mirror = 1.0F - matte;
        const float broad = 1.0F - mirror * (1.0F - crossed);
        const float core = metal::min(surface.roughness, roughness);
        const float skin_variance = roughness_variance(roughness);
        const float lobe = variance_roughness(safe_div(matte * skin_variance + mirror * crossed * roughness_variance(core), broad, skin_variance));
        const float pale = crushed / renewed;
        const float bare = 1.0F - surface.coat.a;
        const bool dull = broad > mirrorless;
        const auto scratched = [&](const float4 color) { return float4(metal::mix(color.rgb, reflectance_scaled(color.rgb, float3(1.0F), float3(1.0F + pale)), bare), color.a); };
        const auto skin = with<&metal_surface_properties::base,
            &metal_surface_properties::subsurface,
            &metal_surface_properties::subsurface_radius,
            &metal_surface_properties::roughness,
            &metal_surface_properties::anisotropy,
            &metal_surface_properties::haze,
            &metal_surface_properties::haze_roughness,
            &metal_surface_properties::haze_anisotropy,
            &metal_surface_properties::coat_roughness,
            &metal_surface_properties::coat_anisotropy>(surface,
            scratched(surface.base),
            scratched(surface.subsurface),
            surface.subsurface_radius / float4(float3(1.0F + pale * bare), 1.0F),
            metal::mix(surface.roughness, dull ? lobe : core, bare),
            surface.anisotropy * (1.0F - bare),
            metal::mix(surface.haze, float4(float3(1.0F), dull ? 0.0F : broad), bare),
            metal::mix(surface.haze_roughness, lobe, bare),
            surface.haze_anisotropy * (1.0F - bare),
            mixed_roughness(metal::min(surface.coat_roughness, roughness), roughness, matte),
            float2(0.0F));
        const auto grooved = [&] {
            const auto body = widened(skin, tilted.slope_covariance * (1.0F / broad));
            const auto coat = widened(skin, tilted.slope_covariance);
            const auto met = dull ? body : skin;
            return with<&metal_surface_properties::roughness, &metal_surface_properties::anisotropy, &metal_surface_properties::coat_roughness, &metal_surface_properties::coat_anisotropy>(
                body, met.roughness, met.anisotropy, coat.coat_roughness, coat.coat_anisotropy);
        };
        return phase_mixed(surface, unseen * broad > 0.0F ? grooved() : skin, metal::min(renewed, 1.0F));
    };
    return renewed > 0.0F ? worked() : surface;
}

[[gnu::always_inline]] inline auto material_abrasion::finished(const Surface_state held, const Abraded own) const -> Surface_state {
    struct Scored {
        Scratched_face cut;
        float breadth = 0.0F;
    };

    const float solid = 1.0F - held.opened().value * safe_div(held.pore_depth.value, held.pore_depth.value + own.scratch);
    const auto drawn = [&]() -> Scored {
        const material_tool_marks tool = passes.first[own.scratcher].tool;
        const material_strands stated = tool.grit.scored();
        const float sinking = safe_div(own.scratch, -stated.depth);
        const Tool_path path = tool.path(held.site, branch(seed, own.scratcher), held.period);
        const Scratched_face marks = tool.scratched<material_strand_visits>(path, 0.0F, path.weight, sinking);
        return {with<&Scratched_face::relief>(marks, path.gathered(marks.relief, held.site)), stated.width * metal::sqrt(sinking)};
    };
    const bool scored = own.scratch * solid > 0.0F && passes.first[own.scratcher].tool.grit.active();
    const Scored scratches = scored ? drawn() : Scored{};
    const Dual<2> marks = scratches.cut.relief.without_unresolved_variance() * solid;
    const Worked_relief relief = scored ? own.relief.marked(own.relief.height + marks, 0.0F, 0.0F, own.scratch, scratches.breadth) : own.relief;
    const auto face = with<&Abraded::renewed, &Abraded::scattered, &Abraded::crushed>(own, own.renewed * solid, own.scattered * solid, own.crushed * solid);
    return relief.left(held).with<&Surface_state::surface, &Surface_state::wear, &Surface_state::height, &Surface_state::coat>(
        face.finished(held.surface, scratches.cut, held.site), metal::max(held.wear, face.renewed), held.height + marks * (1.0F - held.surface.coat.a), held.coat + marks);
}

// --- [SURFACE]

[[gnu::always_inline]] inline auto material_abrasion::met(const Surface_state held) const -> Tool_contact {
    const float span = fold(Steps<field_rows_limit>(passes.count), 0.0F, [&](const uint index, const float widest) {
        const material_tool_marks tool = passes.first[index].tool;
        return tool.reference > 0.0F ? metal::max(widest, tool.bridging) : widest;
    });
    const auto surveyed = [&] {
        const auto& around = held.surroundings;
        const float2 weighed = unrolled<0, material_shape_scales>(float2(0.0F), [&](const int scale, const float2 sum) {
            const float reach = around.finest * metal::exp2(float(material_shape_octaves * scale));
            const float2 convexity = around.shapes[uint(scale)].convexity;
            return sum + metal::abs(convexity.x + convexity.y) * reach * reach * float2(reach, 1.0F);
        });
        const float2 convexity = held.shape(span).convexity;
        return float2(2.0F * safe_div(weighed.x, weighed.y), convexity.x + convexity.y);
    };
    const float2 shape = span > 0.0F ? surveyed() : float2(0.0F);
    const Dual<2> line = face_line(held);
    const Dual<2> ground = held.height - line;
    const Dual<2> face = held.coat - line;
    const float level = metal::max(ground.value, metal::min(face.value, 0.0F));
    const float2 extent = held.recess_extent;
    const Worked_relief relief{
        .height = with<&Dual<2>::value>(ground.value > 0.0F ? ground : face, level),
        .depth = metal::max(metal::abs(level), extent.x),
        .breadth = extent.x > 0.0F && extent.x >= metal::abs(level) ? extent.y : shape.x
    };
    return with<&Tool_contact::crest>(Tool_contact(relief), shape.y);
}

[[gnu::always_inline]] inline auto material_abrasion::lost(const Surface_state held) const -> Dual<2> {
    const Abraded own = worked(held, met(held).whole(held));
    return with<&Dual<2>::variance, &Dual<2>::slope_covariance>(own.loss, own.relief.height.variance, own.relief.height.slope_covariance);
}

[[gnu::always_inline]] inline auto material_abrasion::operator()(const Surface_state held, const Dual<2> taken) const -> Surface_state {
    const Surface_state found = restored(held, taken);
    const Abraded own = worked(held, met(found).grained(held));
    const Dual<2> rise = (taken - own.loss).without_unresolved_variance();
    const auto hiding = [](const Dual<2> face, const Dual<2> relief) { return with<&Dual<2>::variance, &Dual<2>::slope_covariance>(face, relief.variance, relief.slope_covariance); };
    const Dual<2> under = held.coat.value > held.height.value ? found.height : own.relief.height;
    return finished(held.with<&Surface_state::height, &Surface_state::coat, &Surface_state::leveled>(
                        hiding(held.height + rise * (1.0F - held.surface.coat.a), under), hiding(held.coat + rise, own.relief.height), held.leveled.field() - own.relief.crest),
        own);
}

// --- [SCRATCHES]

inline auto material_scratches::cut(const Surface_state held) const -> Strand_contact {
    constexpr float sinking = 0.85F;
    const Tool_path path = tool_path(lay, held.site, strokes.seed, held.period);
    const Strand_contact marks = strokes.contact(path.guide);
    return with<&Strand_contact::height>(marks, path.gathered(marks.height, held.site) * path.weight * yielding(held.hardness.without_unresolved_variance(), reference, sinking));
}

inline auto material_scratches::lost(const Surface_state held) const -> Dual<2> { return max(-cut(held).height, 0.0F); }

inline auto material_scratches::operator()(const Surface_state held, const Dual<2> taken) const -> Surface_state {
    const Strand_contact marks = cut(held);
    const Dual<2> rise = (taken + marks.height).without_unresolved_variance();
    return held.with<&Surface_state::height, &Surface_state::coat>(held.height + rise * (1.0F - held.surface.coat.a), held.coat + rise)
        .replaced(beneath(held.surface, float3(splinters)), filling * marks.coverage(), held.constituent, held.pores);
}

#endif
