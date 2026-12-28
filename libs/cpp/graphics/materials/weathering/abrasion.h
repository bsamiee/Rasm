#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/tool_marks.h"
#include "graphics/shading/fields/rows.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_abrasive {
    float removal PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth it takes off matter of the hardness below, by its load and the time it stays") USUAL(0.0F, 0.0065F);
    float reference PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "Hardness of the matter that depth is stated for, Mohs over 10. 0 for a tool held there until any body is that much lower and level, as a floor is ground")
        USUAL(0.0F, 0.7F);
    float selectivity PARAMETER(
        parameter_unit_one, 0.0F, 8.0F, "Power of its hardness by which matter resists, 0 giving way alike, 1.7 under grains and higher in acid, which eats lime and leaves quartz") USUAL(0.0F, 4.0F);
    float bridging PARAMETER(parameter_unit_meter,
        0.0F,
        100.0F,
        "Length over which the tool stays straight, holding narrower grains to one level and following wider hollows, 0 reaching everywhere as a blast or acid does") USUAL(0.0F, 0.3F);
    float pad PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Width of the pad or the path, its load changing from one to the next, 0 for an even load") USUAL(0.05F, 2.0F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of that load over its mean") USUAL(0.0F, 0.5F);
    float grit PARAMETER(parameter_unit_one,
        0.0F,
        20000.0F,
        "Number of the mesh its grains pass, 24 for a first grind, 80 for a plain floor and 3000 for a polish, 0 for water or acid, which bares each mineral as it broke") USUAL(24.0F, 3000.0F);
    float hardness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Hardness of those grains, Mohs over 10: 1 for diamond, 0.95 for silicon carbide, 0.7 for the sand under a sole") USUAL(0.6F, 1.0F);
    float bite PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Depth a grain sinks into marble over its own width, more under a heavier load and less where it rolls") USUAL(0.01F, 0.2F);
    float tearing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the borders between grains it tears open, half as deep as its grit is wide") USUAL(0.0F, 0.3F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the broken skin in its scratches, a mirror staying between scratches too shallow to scatter light") USUAL(0.3F, 0.7F);
    float whitening PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth of a scratch whose crushed floor scatters as much light again as the sound matter, 0 for one that crushes none")
        USUAL(0.00001F, 0.0005F);
    float scratches PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Mean number of scratches over a point that can be told apart, 0 where all of them join in the roughness") USUAL(0.0F, 2.0F);
    float stroke PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length of such a scratch") USUAL(0.01F, 0.3F);
    float swirl PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Radius a scratch bends in under a turning head, 0 for straight ones") USUAL(0.0F, 0.3F);
    float fan PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Farthest a scratch turns from the lay, every direction alike at half a turn");
    material_lay lay MEANING("Path of the tool over the face");
    uint32_t seed SEED("Draw of the load, the scratches and the torn borders");
#ifdef __METAL_VERSION__
    auto yielded(const Dual<2> matter) const -> Dual<2>;

    auto pressed(const Surface_location at) const -> Dual<2>;

    auto passed(const struct Abraded& before, const struct Abrasion_contact& contact, const Dual<2> load, const Surface_location at, const uint32_t place) const -> struct Abraded;

    auto breadth(const float depth) const -> float;

    auto scored(const float depth, const Surface_location at) const -> struct Strand_contact;
#endif
} material_abrasive;

ROWS(material_abrasive);

typedef struct ROLE(wear, 0.5F) material_abrasion {
    material_abrasive_rows passes MEANING("Grinding stones, pads, brushes, blasts, acid, feet and wheels in the order they met the face");
    float load PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Share of every pass this place took, as a stroke, a picture or a path of traffic drives it") USUAL(0.0F, 2.0F);
    float years PARAMETER(
        parameter_unit_year, 0.0F, 100000.0F, "Years it went on for, each taking the depths of the passes and none before the face was laid, so a repair stays sharp. 0 for work done once")
        USUAL(0.0F, 200.0F);
#ifdef __METAL_VERSION__
    auto tools(const Surface_state held) const -> struct Abrasion;

    auto contact(const Surface_state held, const Dual<2> taken = Dual<2>()) const -> struct Abrasion_contact;
#endif
    WEAR
} material_abrasion;

static_assert(sizeof(material_abrasive) == 68U + sizeof(material_lay) && alignof(material_abrasive) == 4U && sizeof(material_abrasion) == 24U);

#ifdef __METAL_VERSION__

#include "graphics/materials/structure/strands.h"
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

struct Abrasion_contact {
    Dual<2> hardness MEANING("Mohs over 10 of the matter under the tool");
    Dual<2> body MEANING("The same for the whole face, which a tool wider than its grains feels") = hardness.without_unresolved_variance();
    Worked_relief relief MEANING("Face the first tool meets, its height over the line of the face"){};
    Dual<2> edge MEANING("Meters to the border of this grain, negative inside, the lowest number where none is in reach") = -FLT_MAX;
    float breadth MEANING("Width of the grain in meters") = INFINITY;
    bool distinct MEANING("False where the pixel holds many such grains") = true;
    float crest MEANING("Sum of both curvatures of the face over the breadth of a loaded tool, per meter, which bears harder on an arris") = 0.0F;

    auto bordered(const float reach) const -> Dual<2>;
};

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

    auto finished(const metal_surface_properties surface, const Strand_contact cut = {}, const Surface_location at = {}) const -> metal_surface_properties;
};

struct Abrasion {
    material_abrasive_rows passes MEANING("Tools in the order they met the face");
    Surface_location site;
    Surface_location stock;
    Dual<2> load MEANING("Load of every pass over the stated one, as along a wheel path") = 1.0F;
    Abraded start MEANING("Finish the face had before the first of them"){};

    auto operator()(const Abrasion_contact& contact) const -> Abraded;

    auto finished(const Surface_state held, const Abraded& worked) const -> Surface_state;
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

inline auto Abrasion_contact::bordered(const float reach) const -> Dual<2> {
    const float width = breadth / reach;
    const auto near = [&] {
        const Dual<2> depth = min(max(-edge, 0.0F), breadth) / reach;
        return (exp(-depth) + exp(depth - width)) / (1.0F + metal::exp(-width));
    };
    const auto mean = [&] { return Dual<2>(safe_div(2.0F * metal::precise::tanh(0.5F * width), width, 1.0F)); };
    return reach <= 0.0F || (distinct && edge.value == -FLT_MAX) ? Dual<2>() : distinct ? near() : mean();
}

// --- [PASSES]

inline auto material_abrasive::yielded(const Dual<2> matter) const -> Dual<2> {
    constexpr float calcite = 0.3F;
    constexpr float softest = 0.05F;
    constexpr float sharp = 0.8F;
    constexpr float indenting = 3.0F;
    constexpr float blunting = 2.5F;
    const Dual<2> held = max(matter, softest);
    const float varied = 1.0F + 0.5F * selectivity * (selectivity + 1.0F) * held.variance / (held.value * held.value);
    const auto cutting = [&] { return powr(min(powr(held / metal::max(hardness, softest), -indenting) * sharp, 1.0F), blunting); };
    return powr(held / calcite, -selectivity) * varied * (grit > 0.0F ? cutting() : Dual<2>(1.0F));
}

inline auto material_abrasive::pressed(const Surface_location at) const -> Dual<2> { return pad * unevenness > 0.0F ? max(1.0F + undulation(at, pad, seed) * unevenness, 0.0F) : Dual<2>(1.0F); }

[[gnu::always_inline]] inline auto material_abrasive::passed(const Abraded& before, const Abrasion_contact& contact, const Dual<2> load, const Surface_location at, const uint place) const -> Abraded {
    constexpr float lightest = 1.0e-4F;
    constexpr float sharpest = 2.0F;
    constexpr float dissolved = 1.0e-5F;
    constexpr float finer_relief = 7.15e-5F;
    constexpr float phase = 1.6156e7F;
    constexpr float widest = 1.0e3F;

    const bool leveling = reference <= 0.0F;
    const Dual<2> own = yielded(contact.hardness);
    const Dual<2> whole = yielded(contact.body);
    const Dual<2> bearing_load = load * pressed(at) * metal::exp(metal::clamp(0.25F * bridging * contact.crest, -sharpest, sharpest));
    const Dual<2> lowered = (leveling ? load : bearing_load * whole / yielded(reference)) * removal;
    const Dual<2> sunk = lowered * mix(own / whole, 1.0F, contact.bordered(bridging));

    const Worked_relief met = before.relief;
    const Dual<2> proud = leveling ? Dual<2>() : max((met.height - met.crest).without_unresolved_variance(), 0.0F);
    const Dual<2> resting = met.height - proud;
    const Planed_relief plane = with<&Worked_relief::height>(met, resting).planed(bridging, sunk);
    const Dual<2> loss = (resting - plane.height).without_unresolved_variance();
    const float depth = safe_div(loss.value, plane.reached);
    const float scratched = grit > 0.0F ? bite * grain_width(grit) * metal::sqrt(metal::max(bearing_load.value * own.value, lightest)) : dissolved;
    const float kept = metal::saturate(1.0F - safe_div(depth, before.scratch, INFINITY));
    const float made = plane.reached * (1.0F - kept * kept) * -expm1(-safe_div(depth, scratched, INFINITY));
    const float spread = phase * finer_relief * metal::sqrt(scratched);
    const float scattering = grit > 0.0F ? -expm1(-spread * spread) : 1.0F;
    const float scattered = metal::mix(before.scattered, scattering, made);

    const float dished = metal::abs(lowered.value - sunk.value);
    const float broken = safe_div(scattering * made, scattered);
    const float remaining = metal::max(before.scratch - loss.value, 0.0F);
    const bool deepest = scratched * made >= remaining;
    const float2 torn(metal::max(before.splinter.x - loss.value, 0.0F), before.splinter.y);
    const float2 splinter(0.5F * grain_width(grit), tearing);
    return {
        .relief = met.marked(plane.height + proud, lowered, 0.0F, dished, dished > 0.0F ? metal::min(contact.breadth, widest) : 0.0F),
        .loss = before.loss + loss,
        .renewed = metal::mix(before.renewed, 1.0F, made),
        .scattered = scattered,
        .crushed = metal::mix(before.crushed, grit > 0.0F ? safe_div(scratched, whitening) : 0.0F, made),
        .roughness = mixed_roughness(before.roughness, roughness, broken),
        .scratch = deepest ? scratched * made : remaining,
        .scratcher = deepest ? place : before.scratcher,
        .splinter = splinter.y > 0.0F && splinter.x >= torn.x ? splinter : torn
    };
}

inline auto material_abrasive::breadth(const float depth) const -> float { return 2.0F * metal::sqrt(grain_width(grit) * depth); }

[[gnu::always_inline]] inline auto material_abrasive::scored(const float depth, const Surface_location at) const -> Strand_contact {
    const Tool_path path = tool_path(lay, at, seed);
    const float bend = safe_div(1.0F, swirl);
    const material_strands grooves{
        .length = stroke,
        .length_spread = 1.0F,
        .width = breadth(depth),
        .width_spread = 1.0F,
        .depth = -depth,
        .depth_spread = 1.0F,
        .curvature = bend,
        .curvature_spread = 0.25F * bend,
        .orientation_spread = fan,
        .density = scratches,
        .taper = 0.5F,
        .displaced = 0.15F,
        .effaced = 0.8F,
        .seed = path.key
    };
    return grooves.contact(path.guide);
}

[[gnu::always_inline]] inline auto Abrasion::operator()(const Abrasion_contact& contact) const -> Abraded {
    constexpr float run = 6.0F;
    const Abraded worked = fold(Steps<field_rows_limit>(passes.count), with<&Abraded::relief>(start, contact.relief), [&](const uint index, const Abraded& before) {
        const material_abrasive pass = passes.first[index];
        return pass.removal * load.value > 0.0F ? pass.passed(before, contact, load, site, index) : before;
    });
    const float width = worked.splinter.x;
    const float share = worked.splinter.y;
    const auto torn = [&] {
        const bool strewn = share < 1.0F;
        const Dual<2> field = strewn ? undulation(stock, run * width, branch(passes.first[0].seed, 1U)) + normal_quantile(share) : Dual<2>(1.0F);
        const Dual<2> opening = strewn ? Profile<Ramp_shape>{}.averaged(field) : field;
        const Dual<2> depth = opening.value <= 0.0F ? Dual<2>()
                              : contact.distinct    ? splintered(contact.edge / width, opening)
                                                    : Profile<Splintered_border>{{0.5F * contact.breadth / width}}.averaged(field);
        return with<&Abraded::relief, &Abraded::loss, &Abraded::renewed, &Abraded::scattered>(worked,
            with<&Worked_relief::height>(worked.relief, worked.relief.height - depth * width),
            worked.loss + depth * width,
            metal::mix(worked.renewed, 1.0F, depth.value),
            metal::mix(worked.scattered, 1.0F, depth.value));
    };
    return width * share > 0.0F && contact.edge.value > -FLT_MAX ? torn() : worked;
}

// --- [FINISH]

[[gnu::always_inline]] inline auto Abraded::finished(const metal_surface_properties surface, const Strand_contact cut, const Surface_location at) const -> metal_surface_properties {
    constexpr float mirrorless = 0.99F;
    const auto worked = [&] {
        const Dual<2> tilted = metric_relief(at, cut.height);
        const float unseen = tilted.slope_variance();
        const float crossed = cut.coverage() * safe_div(unseen, unseen + metal::length_squared(tilted.slope));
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
            const auto slopes = cut.height.slope_covariance;
            const auto body = widened(skin, hidden(slopes * (1.0F / broad)), at);
            const auto coat = widened(skin, hidden(slopes), at);
            return with<&metal_surface_properties::roughness,
                &metal_surface_properties::anisotropy,
                &metal_surface_properties::haze_roughness,
                &metal_surface_properties::haze_anisotropy,
                &metal_surface_properties::coat_roughness,
                &metal_surface_properties::coat_anisotropy>(
                skin, dull ? body.roughness : skin.roughness, dull ? body.anisotropy : skin.anisotropy, body.haze_roughness, body.haze_anisotropy, coat.coat_roughness, coat.coat_anisotropy);
        };
        return phase_mixed(surface, unseen * broad > 0.0F ? grooved() : skin, metal::min(renewed, 1.0F));
    };
    return renewed > 0.0F ? worked() : surface;
}

[[gnu::always_inline]] inline auto Abrasion::finished(const Surface_state held, const Abraded& worked) const -> Surface_state {
    const float solid = 1.0F - held.opened().value * safe_div(held.pore_depth.value, held.pore_depth.value + worked.scratch);
    const bool scored = worked.scratch * solid > 0.0F && passes.first[worked.scratcher].grit * passes.first[worked.scratcher].scratches > 0.0F;
    const auto drawn = [&] {
        const material_abrasive pass = passes.first[worked.scratcher];
        return pass.scored(worked.scratch, site);
    };
    const auto marked = [&](const Dual<2> marks) {
        const material_abrasive pass = passes.first[worked.scratcher];
        return worked.relief.marked(worked.relief.height + marks, 0.0F, 0.0F, worked.scratch, pass.breadth(worked.scratch));
    };
    const Strand_contact cut = scored ? drawn() : Strand_contact{};
    const Dual<2> marks = cut.height.without_unresolved_variance() * solid;
    const auto face = with<&Abraded::renewed, &Abraded::scattered, &Abraded::crushed>(worked, worked.renewed * solid, worked.scattered * solid, worked.crushed * solid);
    return (scored ? marked(marks) : worked.relief)
        .left(held)
        .with<&Surface_state::surface, &Surface_state::wear, &Surface_state::height, &Surface_state::coat>(
            face.finished(held.surface, cut, site), metal::max(held.wear, face.renewed), held.height + marks * (1.0F - held.surface.coat.a), held.coat + marks);
}

// --- [SURFACE]

[[gnu::always_inline]] inline auto material_abrasion::tools(const Surface_state held) const -> Abrasion {
    return {.passes = passes, .site = held.site, .stock = held.stock, .load = load * (years > 0.0F ? metal::min(years, held.age) : 1.0F)};
}

[[gnu::always_inline]] inline auto material_abrasion::contact(const Surface_state held, const Dual<2> taken) const -> Abrasion_contact {
    const float span = fold(Steps<field_rows_limit>(passes.count), 0.0F, [&](const uint index, const float widest) {
        const material_abrasive pass = passes.first[index];
        return pass.reference > 0.0F ? metal::max(widest, pass.bridging) : widest;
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
    const Dual<2> body = held.body_hardness > 0.0F ? Dual<2>(held.body_hardness) : held.hardness.without_unresolved_variance();
    const Dual<2> line = (metal::isfinite(held.bed.value) ? held.bed.without_unresolved_variance() : Dual<2>()) - held.leveled.field();
    const Dual<2> ground = held.height + taken - line;
    const Dual<2> face = held.coat + taken - line;
    const float level = metal::max(ground.value, metal::min(face.value, 0.0F));
    const Dual<2> relief = ground.value > 0.0F ? ground : face;
    const float2 extent = held.recess_extent;
    return {
        .hardness = body,
        .body = body,
        .relief = {.height = with<&Dual<2>::value>(relief, level), .depth = metal::max(metal::abs(level), extent.x), .breadth = extent.x > 0.0F && extent.x >= metal::abs(level) ? extent.y : shape.x},
        .crest = shape.y
    };
}

[[gnu::always_inline]] inline auto material_abrasion::lost(const Surface_state held) const -> Dual<2> { return tools(held)(contact(held)).loss; }

[[gnu::always_inline]] inline auto material_abrasion::operator()(const Surface_state held, const Dual<2> taken) const -> Surface_state {
    const Abrasion passing = tools(held);
    const Abrasion_contact met = contact(held, taken);
    const float bare = 1.0F - held.surface.coat.a;
    const bool grained = bare > 0.5F;
    const float breadth = grained ? held.constituent_breadth : INFINITY;
    const Abraded own = passing(with<&Abrasion_contact::hardness, &Abrasion_contact::edge, &Abrasion_contact::breadth, &Abrasion_contact::distinct>(
        met, mix(met.body, held.hardness, bare), grained ? held.constituent_edge : Dual<2>(-FLT_MAX), breadth, breadth > held.site.footprint()));
    const Dual<2> rise = (taken - own.loss).without_unresolved_variance();
    const auto planed = [&](const Dual<2> face) { return with<&Dual<2>::variance, &Dual<2>::slope_covariance>(face, own.relief.height.variance, own.relief.height.slope_covariance); };
    const Dual<2> height = held.height + rise * bare;
    const bool covered = held.coat.value > held.height.value;
    return passing.finished(
        held.with<&Surface_state::height, &Surface_state::coat, &Surface_state::leveled>(covered ? height : planed(height), planed(held.coat + rise), held.leveled.field() - own.relief.crest), own);
}

#endif
