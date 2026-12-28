#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/fields/rows.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_abrasive {
    float cut PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth of the plane it grinds hard and soft matter to alike, 0 for a pad, a brush or feet") USUAL(0.0F, 0.0065F);
    float wear PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth its load takes from matter as hard as marble, more from softer matter and less from harder") USUAL(0.0F, 0.0005F);
    float grit PARAMETER(parameter_unit_one,
        0.0F,
        20000.0F,
        "Number of the mesh its grains pass, 24 for a first grind, 80 for a plain floor and 3000 for a polish. 0 for water or air alone, which bares each mineral as it broke") USUAL(24.0F, 3000.0F);
    float hardness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Hardness of its grains, Mohs over 10: 1 for diamond, 0.95 for silicon carbide, 0.7 for the sand under a sole") USUAL(0.6F, 1.0F);
    float bridging PARAMETER(
        parameter_unit_meter, 0.0F, 10.0F, "Distance it spans before it sinks into softer matter, rounding hard borders over that distance. 0 for a blast, wider than the grains for a stone")
        USUAL(0.0F, 0.05F);
    float pad PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between places it pressed harder, 0 for an even load") USUAL(0.05F, 2.0F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the load over its mean") USUAL(0.0F, 0.5F);
    float tearing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the borders between grains it tears open, half as deep as its grit is wide") USUAL(0.0F, 0.3F);
    uint32_t seed SEED("Draw of the load and of the torn borders");
#ifdef __METAL_VERSION__
    auto yielded(const Dual<2> matter) const -> Dual<2>;

    auto pressed(const Surface_location at) const -> Dual<2>;

    auto passed(const struct Abraded& before, const struct Abrasion_contact& contact, const Dual<2>& plane, const Dual<2>& load) const -> struct Abraded;
#endif
} material_abrasive;

ROWS(material_abrasive);

typedef struct ROLE(wear, 0.5F) material_abrasion {
    material_abrasive_rows passes MEANING("Grinding stones, pads, brushes, blasts, water, feet and wheels in the order they met the face");
    float load PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Share of every pass this place took, as a stroke, a picture or a path of traffic drives it") USUAL(0.0F, 2.0F);
    uint32_t reserved;
#ifdef __METAL_VERSION__
    auto worked(const Surface_state held) const -> struct Abraded;

    auto lost(const Surface_state held) const -> Surface_loss;

    auto operator()(const Surface_state held, const Dual<2> taken) const -> Surface_state;
#endif
} material_abrasion;

static_assert(sizeof(material_abrasive) == 36U && alignof(material_abrasive) == 4U && sizeof(material_abrasion) == 24U);

#ifdef __METAL_VERSION__

#include "graphics/materials/structure/relief.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/gaussian_field.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"

struct Abrasion_contact {
    Dual<2> hardness MEANING("Mohs over 10 of the matter under the tool, 0 taken as marble");
    Dual<2> body MEANING("The same for the whole face, which the tool feels at a border") = hardness;
    Dual<2> level MEANING("Meters the face stood over the plane the first tool rests on, with the variance a pixel hides") = 0.0F;
    Dual<2> hollow MEANING("Meters it lies under the plane the tools reached, as in a pore, a socket or a washed joint, 0 where they cut through it") = 0.0F;
    Dual<2> edge MEANING("Meters to the border of this grain, negative inside") = -FLT_MAX;
    float breadth MEANING("Width of the grain in meters") = FLT_MAX;
    bool distinct MEANING("False where the pixel holds many such grains") = true;
    float crest MEANING("Sum of both curvatures of the face over the breadth of a soft tool, per meter, which bears harder on an arris") = 0.0F;

    auto bordered(const float reach) const -> Dual<2>;
};

struct Abraded {
    Dual<2> face MEANING("Meters the face stands over the highest places there were, as in the contact");
    Dual<2> loss MEANING("Meters taken from this matter");
    Dual<2> met MEANING("Share of the face the tools reached");
    Dual<2> torn MEANING("Share of the face torn open at a border, 1 at the bottom of a splinter");
    Dual<2> lowered MEANING("Meters the plane the tools rest on has come down");
    float renewed MEANING("Share of the face whose finish is now that of the tools") = 0.0F;
    float scattered MEANING("Share whose highlight scratches spread") = 0.0F;
    float crushed MEANING("Light the crushed skin scatters over that of the sound matter") = 0.0F;
    float scratch MEANING("Meters the scratches left standing reach down") = 0.0F;
    float2 splinter MEANING("Width in meters of the splinters torn at a border, and the share of the borders that lost them") = 0.0F;

    auto joined(const Abraded& other, const Dual<2>& area) const -> Abraded;

    auto finished(const metal_surface_properties surface) const -> metal_surface_properties;
};

struct Abrasion {
    material_abrasive_rows passes MEANING("Tools in the order they met the face");
    Surface_location site;
    Surface_location stock;
    Dual<2> load MEANING("Load of every pass over the stated one, as along a wheel path") = 1.0F;
    Abraded start MEANING("Finish the face had before the first of them"){};

    auto depth(const Dual<2> body) const -> Dual<2>;

    auto operator()(const Abrasion_contact& contact) const -> Abraded;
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

static inline auto above(const Dual<2> height) -> Dual<2> {
    const auto spread = [&] {
        const float deviation = metal::sqrt(height.variance);
        const float standard = height.value / deviation;
        const float share = normal_survival(-standard);
        const float density = normal_density(standard);
        const Dual<2> mean = height.mapped(height.value * share + deviation * density, share, density / deviation);
        const float power = (height.value * height.value + height.variance) * share + height.value * deviation * density;
        const auto slopes = height.slope_covariance * share + Dual<2>::outer(height.slope, height.slope * (share * (1.0F - share)));
        return Dual<2>{mean.value, mean.slope, mean.curvature, metal::fdim(power, mean.value * mean.value), slopes};
    };
    return height.variance > 0.0F ? spread() : max(height, 0.0F);
}

inline auto material_abrasive::yielded(const Dual<2> matter) const -> Dual<2> {
    constexpr float marble = 0.3F;
    constexpr float softest = 0.05F;
    constexpr float falling = 1.7F;
    constexpr float sharp = 0.8F;
    constexpr float blunting = 2.5F;
    const Dual<2> held = matter.value > 0.0F ? max(matter, softest) : Dual<2>(marble);
    const Dual<2> bite = min(powr(held / metal::max(hardness, softest), -3.0F) * sharp, 1.0F);
    return powr(held * (1.0F / marble), -falling) * powr(bite, blunting);
}

inline auto material_abrasive::pressed(const Surface_location at) const -> Dual<2> { return pad * unevenness > 0.0F ? max(1.0F + undulation(at, pad, seed) * unevenness, 0.0F) : Dual<2>(1.0F); }

inline auto material_abrasive::passed(const Abraded& before, const Abrasion_contact& contact, const Dual<2>& plane, const Dual<2>& load) const -> Abraded {
    constexpr float coarsest = 0.0427F;
    constexpr float mesh = -1.222F;
    constexpr float scored = 0.1F;
    constexpr float bared = 1.0e-5F;
    constexpr float smoothed = 7.15e-5F;
    constexpr float phase = 1.6156e7F;
    constexpr float skin = 2.5e-4F;
    constexpr float lightest = 1.0e-4F;
    constexpr float sharpest = 2.0F;
    const Dual<2> pressing = load * metal::exp(metal::clamp(0.25F * bridging * contact.crest, -sharpest, sharpest));
    const Dual<2> sunk = pressing * wear;
    const Dual<2> resting = before.lowered + plane;
    const Dual<2> proud = before.face + resting;
    const Dual<2> planed = plane.value > 0.0F ? above(proud) : Dual<2>();
    const Dual<2> own = yielded(contact.hardness);
    const auto pressed_in = [&] {
        const Dual<2> share = 1.0F + (contact.level + resting) / sunk;
        return sunk * (share.variance > 0.0F ? Profile<Ramp_shape>{}.averaged(share) : saturate(share)) * mix(own, yielded(contact.body), contact.bordered(bridging));
    };
    const Dual<2> worn = sunk.value > 0.0F ? pressed_in() : Dual<2>();
    const Dual<2> loss = planed + worn;
    const Dual<2> lowered = resting + sunk;
    const Dual<2> met = lowered.value > 0.0F ? positive_share(contact.level + lowered) : before.met;
    const float grain = grit > 0.0F ? coarsest * metal::powr(grit, mesh) : 0.0F;
    const float scratched = grit > 0.0F ? scored * grain * metal::sqrt(metal::max(pressing.value * own.value, lightest)) : bared;
    const float standing = metal::saturate(1.0F - safe_div(loss.value, before.scratch, INFINITY));
    const float made = met.value * (1.0F - standing * standing) * (1.0F - metal::exp(-loss.value / scratched));
    const float spread = phase * smoothed * metal::sqrt(scratched);
    const float scattering = grit > 0.0F ? 1.0F - metal::exp(-spread * spread) : 1.0F;
    const float2 torn(metal::max(before.splinter.x - loss.value, 0.0F), before.splinter.y);
    const float2 splinter(0.5F * grain, tearing);
    return {
        .face = (plane.value > 0.0F ? -above(-proud) - resting : before.face) - worn,
        .loss = before.loss + loss,
        .met = met,
        .lowered = lowered,
        .renewed = metal::mix(before.renewed, 1.0F, made),
        .scattered = metal::mix(before.scattered, scattering, made),
        .crushed = metal::mix(before.crushed, grain / skin, made),
        .scratch = metal::max(scratched * made, before.scratch - loss.value),
        .splinter = splinter.y > 0.0F && splinter.x >= torn.x ? splinter : torn
    };
}

inline auto Abrasion::depth(const Dual<2> body) const -> Dual<2> {
    return fold(Steps<field_rows_limit>(passes.count), Dual<2>(), [&](const uint index, const Dual<2>& before) {
        const material_abrasive pass = passes.first[index];
        return before + load * pass.cut + (pass.wear > 0.0F ? load * pass.pressed(site) * pass.yielded(body) * pass.wear : Dual<2>());
    });
}

inline auto Abrasion::operator()(const Abrasion_contact& given) const -> Abraded {
    constexpr float run = 6.0F;
    const auto sunken = [&] { return with<&Abrasion_contact::level>(given, given.level - given.hollow - depth(given.body) * positive_share(given.hollow - finest_relief)); };
    const Abrasion_contact contact = given.hollow.value > 0.0F ? sunken() : given;
    const Abraded worked = fold(Steps<field_rows_limit>(passes.count), with<&Abraded::face>(start, contact.level), [&](const uint index, const Abraded& before) {
        const material_abrasive pass = passes.first[index];
        return pass.passed(before, contact, load * pass.cut, load * pass.pressed(site));
    });
    const float width = worked.splinter.x;
    const float share = worked.splinter.y;
    const auto torn = [&] {
        const bool scattered = share < 1.0F;
        const Dual<2> field = scattered ? undulation(stock, run * width, branch(passes.first[0].seed, 1U)) + normal_quantile(share) : Dual<2>(1.0F);
        const Dual<2> opening = scattered ? Profile<Ramp_shape>{}.averaged(field) : field;
        const Dual<2> depth = opening.value <= 0.0F ? Dual<2>()
                              : contact.distinct    ? splintered(contact.edge / width, opening)
                                                    : Profile<Splintered_border>{{0.5F * contact.breadth / width}}.averaged(field);
        return with<&Abraded::face, &Abraded::loss, &Abraded::torn, &Abraded::renewed, &Abraded::scattered>(
            worked, worked.face - depth * width, worked.loss + depth * width, depth, metal::mix(worked.renewed, 1.0F, depth.value), metal::mix(worked.scattered, 1.0F, depth.value));
    };
    return width * share > 0.0F && contact.edge.value > -FLT_MAX ? torn() : worked;
}

// --- [FINISH]

inline auto Abraded::joined(const Abraded& other, const Dual<2>& area) const -> Abraded {
    return {
        .face = face + area * other.face,
        .loss = loss + area * other.loss,
        .met = met + area * other.met,
        .torn = torn + area * other.torn,
        .lowered = lowered + area * other.lowered,
        .renewed = renewed + area.value * other.renewed,
        .scattered = scattered + area.value * other.scattered,
        .crushed = crushed + area.value * other.crushed,
        .scratch = metal::max(scratch, other.scratch * float(area.value > 0.0F)),
        .splinter = splinter.x > other.splinter.x ? splinter : other.splinter
    };
}

static inline auto bruised(const float3 color, const float bruising) -> float3 { return bruising > 0.0F ? reflectance_scaled(color, float3(1.0F), float3(1.0F + bruising)) : color; }

inline auto Abraded::finished(const metal_surface_properties surface) const -> metal_surface_properties {
    constexpr float groove = 0.55F;
    const auto worked = [&] {
        const auto fourth = [](const float value) { return value * value * (value * value); };
        const float share = metal::min(renewed, 1.0F);
        const float matte = metal::saturate(scattered / renewed);
        const float pale = crushed / renewed;
        const float bare = 1.0F - surface.coat.a;
        const float core = metal::min(surface.roughness, groove);
        const float film = metal::min(surface.coat_roughness, groove);
        const auto scratched = [&](const float4 color) { return float4(metal::mix(color.rgb, bruised(color.rgb, pale), bare), color.a); };
        const auto face = with<&metal_surface_properties::base,
            &metal_surface_properties::subsurface,
            &metal_surface_properties::subsurface_radius,
            &metal_surface_properties::roughness,
            &metal_surface_properties::anisotropy,
            &metal_surface_properties::haze,
            &metal_surface_properties::haze_roughness,
            &metal_surface_properties::haze_anisotropy,
            &metal_surface_properties::coat_roughness>(surface,
            scratched(surface.base),
            scratched(surface.subsurface),
            surface.subsurface_radius / float4(float3(1.0F + pale * bare), 1.0F),
            core,
            surface.anisotropy * (1.0F - bare),
            metal::mix(surface.haze, float4(float3(1.0F), matte), bare),
            metal::mix(surface.haze_roughness, groove, bare),
            surface.haze_anisotropy * (1.0F - bare),
            metal::sqrt(metal::sqrt(metal::mix(fourth(film), fourth(groove), matte))));
        return phase_mixed(surface, face, share);
    };
    return renewed > 0.0F ? worked() : surface;
}

// --- [SURFACE]

inline auto material_abrasion::worked(const Surface_state held) const -> Abraded {
    const float span = fold(Steps<field_rows_limit>(passes.count), 0.0F, [&](const uint index, const float widest) {
        const material_abrasive pass = passes.first[index];
        return pass.cut > 0.0F ? widest : metal::max(widest, pass.bridging);
    });
    const float2 convexity = span > 0.0F ? held.shape(span).convexity : float2(0.0F);
    const Abrasion tools{.passes = passes, .site = held.site, .stock = held.stock, .load = load};
    return tools({.hardness = held.hardness, .edge = held.edge.value < 0.0F ? held.edge : Dual<2>(-FLT_MAX), .crest = convexity.x + convexity.y});
}

inline auto material_abrasion::lost(const Surface_state held) const -> Surface_loss { return {worked(held).loss, held.site, held.stock}; }

inline auto material_abrasion::operator()(const Surface_state held, const Dual<2> taken) const -> Surface_state {
    const float solid = 1.0F - held.pores.value;
    const Abraded own = worked(held);
    const auto reached = with<&Abraded::renewed, &Abraded::scattered, &Abraded::crushed>(own, own.renewed * solid, own.scattered * solid, own.crushed * solid);
    return held.with<&Surface_state::surface, &Surface_state::wear>(reached.finished(held.surface), metal::max(held.wear, reached.renewed)).raised(taken.without_unresolved_variance() - own.loss);
}

#endif
