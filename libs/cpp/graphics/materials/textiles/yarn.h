#pragma once

#include "../coatings/dye.h"
#include "../stage.h"
#include "../structure/strands.h"

// --- [TYPES] ---------------------------------------------------------------------------

// --- [FIBERS]

typedef struct material_fiber {
    simd_float4 color MEANING("Color of a mass of these fibers, linear Rec.709, then the share of light a single layer of yarn lets through");
    simd_float4 blend MEANING("Color of a second fiber spun among them, then its share");
    float diameter PARAMETER(parameter_unit_meter, 0.000001F, 0.001F, "Diameter of a fiber") USUAL(0.00001F, 0.00005F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness along a fiber: filament silk low, scaled wool high") USUAL(0.2F, 0.6F);
    float ior PARAMETER(parameter_unit_one, 1.0F, 2.5F, "Refractive index") USUAL(1.46F, 1.64F);
    float disorder PARAMETER(parameter_unit_radian, 0.0F, 1.5F, "Angle fibers of a bundle cross each other at, 0 for combed filament") USUAL(0.02F, 0.4F);
    float mottle PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of tone between bundles of fibers") USUAL(0.02F, 0.2F);
    float relief PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height of a bundle over its width") USUAL(0.05F, 0.3F);
} material_fiber;

// --- [YARNS]

typedef struct material_yarn {
    material_fiber fiber;
    simd_float4 core MEANING("Color of the fibers dye never reached, linear Rec.709, then the depth of wear that bares them all at a crest");
    float diameter PARAMETER(parameter_unit_meter, 0.00001F, 0.05F, "Mean diameter of the round, unpressed yarn") USUAL(0.0001F, 0.003F);
    uint32_t plies PARAMETER(parameter_unit_one, 1, 8, "Strands twisted into the yarn");
    float ply_twist PARAMETER(parameter_unit_per_meter, -5000.0F, 5000.0F, "Turns of the plies about each other, Z-twist above 0") USUAL(-800.0F, 800.0F);
    float twist PARAMETER(parameter_unit_per_meter, -5000.0F, 5000.0F, "Turns of the fibers about their ply, Z-twist above 0") USUAL(-1200.0F, 1200.0F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of thickness over its mean") USUAL(0.02F, 0.3F);
    float reach PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Length over which thickness changes") USUAL(0.005F, 0.05F);
    float slubs PARAMETER(parameter_unit_per_meter, 0.0F, 1000.0F, "Thick places per meter") USUAL(0.0F, 30.0F);
    float slub_length PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Length of a thick place") USUAL(0.003F, 0.05F);
    float slub_swell PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Thickness a thick place gains over the mean") USUAL(0.3F, 1.5F);
    float shade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of tone between one yarn and the next, and along each") USUAL(0.0F, 0.2F);
    float wander PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of a yarn's place over its diameter") USUAL(0.0F, 0.2F);
} material_yarn;

typedef struct material_hairs {
    material_strands strands MEANING("Loose fibers over the cloth");
    simd_float4 color MEANING("Color of a loose fiber, linear Rec.709, then its share against the color of the cloth under it");
    float lift PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Height the farthest loose fiber stands at") USUAL(0.0F, 0.002F);
    float fuzz PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the cloth under fibers too fine to see one by one") USUAL(0.0F, 0.4F);
    float lie PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How flat those fibers lie, upright at 0") USUAL(0.2F, 0.7F);
    STAGE
} material_hairs;

// --- [FINISHING]

typedef struct material_fading {
    simd_float4 undyed MEANING("Color of the fiber without its dye, linear Rec.709");
    float exposure PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Light and washing taken, in lifetimes of the dye") USUAL(0.0F, 2.0F);
    float rubbing PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Further loss on the crowns of yarns, in the same lifetimes") USUAL(0.0F, 2.0F);
    float relief PARAMETER(parameter_unit_meter, 0.000001F, 0.1F, "Height over which rubbing fades out below the crowns") USUAL(0.00005F, 0.002F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of exposure over the cloth") USUAL(0.0F, 0.6F);
    float reach PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance between places of strong and weak exposure") USUAL(0.02F, 0.5F);
    uint32_t seed MEANING("Draw of the exposure");
    STAGE
} material_fading;

typedef struct material_pilling {
    float spacing PARAMETER(parameter_unit_meter, 0.0005F, 1.0F, "Distance between places a pill can form") USUAL(0.002F, 0.02F);
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of those places holding one");
    float size PARAMETER(parameter_unit_meter, 0.0001F, 0.02F, "Diameter of the largest pill") USUAL(0.0005F, 0.004F);
    float height PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height of a pill over its diameter") USUAL(0.2F, 0.6F);
    float fiber PARAMETER(parameter_unit_meter, 0.000001F, 0.001F, "Diameter of the fibers wound into it");
    float pale PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the dye a pill lost");
    uint32_t seed MEANING("Draw of the pills");
    STAGE
} material_pilling;

typedef struct material_folds {
    material_strands lines MEANING("Folds pressed into the cloth");
    float wear PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the dye lost along a fold") USUAL(0.0F, 0.4F);
    STAGE
} material_folds;

typedef struct material_stain {
    simd_float4 color MEANING("Color the liquid leaves on white cloth, linear Rec.709");
    float spacing PARAMETER(parameter_unit_meter, 0.005F, 10.0F, "Distance between spills") USUAL(0.05F, 1.0F);
    float size PARAMETER(parameter_unit_meter, 0.001F, 2.0F, "Radius of the largest spill") USUAL(0.01F, 0.1F);
    float strength PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Matter left inside a spill against a full stain") USUAL(0.05F, 1.0F);
    float tide PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Matter drying carried to the edge") USUAL(0.0F, 2.0F);
    float rim PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Width of that edge") USUAL(0.0005F, 0.004F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far the edge strays, over the radius") USUAL(0.05F, 0.4F);
    uint32_t seed MEANING("Draw of the spills");
    STAGE
} material_stain;

#ifdef __METAL_VERSION__

#include "../../shading/gradient_noise.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float ply_overlap = 1.3F;
constexpr constant float yarn_limb = 0.985F;
constexpr constant float yarn_round_slope = 0.8F;
constexpr constant float yarn_bundle_slope = 0.2F;
constexpr constant float fiber_scatter = 0.1F;

// --- [SAMPLES]

struct Cloth_sample {
    float3 color;
    float cover;
    float height;
    float3 normal;
    float3 spread;
    float3 axial;
    float3 lateral;
    float optics;
    float passing;
    float lead;
    uint element;

    friend auto operator+(const Cloth_sample a, const Cloth_sample b) -> Cloth_sample {
        const bool second = b.lead > a.lead;
        return {a.color + b.color, a.cover + b.cover, a.height + b.height, a.normal + b.normal, a.spread + b.spread, a.axial + b.axial, a.lateral + b.lateral, a.optics + b.optics, a.passing + b.passing, metal::max(a.lead, b.lead), second ? b.element : a.element};
    }

    friend auto operator*(const Cloth_sample a, const float weight) -> Cloth_sample {
        return {a.color * weight, a.cover * weight, a.height * weight, a.normal * weight, a.spread * weight, a.axial * weight, a.lateral * weight, a.optics * weight, a.passing * weight, a.lead * weight, a.element};
    }

    auto directions() const -> metal::float3x3 {
        const float share = 1.0F / metal::max(cover, FLT_MIN);
        return metal::float3x3(float3(axial.x, lateral.z, lateral.y) * share, float3(lateral.z, axial.y, lateral.x) * share, float3(lateral.y, lateral.x, axial.z) * share);
    }
};

struct Fiber_bundle {
    float rise;
    float2 slope;
    float tone;
    float rank;
    float seen;
};

struct Undulation {
    float4 value;
    float4 slope;
};

struct Yarn_path {
    float along;
    float across;
    float2 heading;
    float lift;
    float climb;
    float flatness;
    float width;
    uint key;
    float crest;
};

struct Yarn_section {
    Yarn_path path;
    Undulation wander;
    float height;
    float2 slope;
    float cover;
    float radius;
    float turn;
    float drift;
    float3 axis;
    uint ply;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [VARIATION]

static inline auto undulation(const uint key, const float at) -> Undulation {
    const float whole = metal::floor(at);
    const float local = at - whole;
    const uint cell = as_type<uint>(int(whole));
    const float4 first = 2.0F * unit_draws(pcg(uint4(key, cell, 0U, 1U))) - 1.0F;
    const float4 second = 2.0F * unit_draws(pcg(uint4(key, cell + 1U, 0U, 1U))) - 1.0F;
    const float rest = local * (1.0F - local);
    constexpr float deviation = 0.4915F;
    return {metal::mix(first, second, smootherstep(local)) / deviation, (second - first) * (30.0F * rest * rest / deviation)};
}

static inline auto yarn_wander(const material_yarn yarn, const uint key, const float along) -> Undulation {
    constexpr float octave = 5.3F;
    const Undulation near = undulation(key, along / yarn.reach);
    const Undulation far = undulation(key ^ 0x9E3779B9U, along / (octave * yarn.reach));
    return {M_SQRT1_2_F * (near.value + far.value), M_SQRT1_2_F * (near.slope + far.slope / octave) / yarn.reach};
}

static inline auto yarn_slub(const material_yarn yarn, const uint key, const float along) -> float2 {
    const float cell = metal::max(1.0F / metal::max(yarn.slubs, FLT_MIN), 2.0F * yarn.slub_length);
    const float place = along / cell;
    const auto bump = [&](const float site) {
        const float4 draw = unit_draws(pcg(uint4(key, as_type<uint>(int(site)), 0U, 2U)));
        const float half_length = yarn.slub_length * (0.5F + draw.z);
        const float t = metal::clamp((place - site - draw.x) * cell / half_length, -1.0F, 1.0F);
        const float s = 1.0F - t * t;
        const float swell = float(draw.y < cell * yarn.slubs) * yarn.slub_swell * draw.w * 2.0F;
        return swell * float2(s * s, -4.0F * t * s / half_length);
    };
    const float site = metal::floor(place - 0.5F);
    return yarn.slubs > 0.0F ? bump(site) + bump(site + 1.0F) : float2(0.0F);
}

// --- [SECTIONS]

static inline auto yarn_section(const material_yarn yarn, const Yarn_path path, const float pixel) -> Yarn_section {
    const Undulation wander = yarn_wander(yarn, path.key, path.along);
    const float2 slub = yarn_slub(yarn, path.key, path.along);
    const float thickness = metal::exp(yarn.unevenness * wander.value.x) * (1.0F + slub.x);
    const float radius = 0.5F * yarn.diameter * thickness;
    const float widening = path.width * metal::rsqrt(path.flatness);
    const float squash = metal::sqrt(path.flatness / thickness);
    const float grade = 0.5F * (yarn.unevenness * wander.slope.x + slub.y / (1.0F + slub.x));
    const float across = path.across - yarn.wander * yarn.diameter * wander.value.y;

    const float count = float(metal::max(yarn.plies, 1U));
    const float ply = yarn.plies > 1U ? radius / (1.0F + 1.0F / metal::sin(M_PI_F / count)) : radius;
    const float arm = radius - ply;
    const float bulk = yarn.plies > 1U ? ply_overlap * ply : ply;
    const float rate = math_tau * yarn.ply_twist;
    const float start = unit_draws(pcg(uint3(path.key, 7U, 0U))).x;

    const auto laid = [&](const uint index, const Yarn_section held) {
        const float2 turned = bearing(rate * path.along + math_tau * (start + float(index) / count));
        const float drift = -arm * rate * turned.y * widening;
        const float center = arm * turned.x * widening;
        const float half_width = bulk * widening;
        const float t = (across - center) / half_width;
        const float inside = metal::min(metal::abs(t), yarn_limb);
        const float dome = metal::sqrt((1.0F - inside) * (1.0F + inside));
        const float height = path.lift + squash * (arm * turned.y + bulk * dome);
        const float fall = metal::abs(t) < yarn_limb ? -squash * bulk * t / dome : 0.0F;
        const float2 slope(path.climb + squash * (arm * rate * turned.x + bulk * dome * grade) - fall * drift / half_width, fall / half_width);
        const float cover = metal::saturate(0.5F + (1.0F - metal::abs(t)) * half_width / pixel);
        const float3 axis = metal::normalize(float3(1.0F, drift, arm * rate * turned.x * squash + path.climb));
        const bool upper = cover > 0.0F && (held.cover <= 0.0F || height > held.height);
        const Yarn_section next{path, wander, height, slope, metal::max(cover, held.cover), half_width, metal::asin(metal::copysign(inside, t)), drift, axis, index};
        Yarn_section kept = held;
        kept.cover = next.cover;
        return upper ? next : kept;
    };
    return fold(0U, uint(count), 1U, Yarn_section{path, wander, -INFINITY, float2(0.0F), 0.0F, radius, 0.0F, 0.0F, float3(1.0F, 0.0F, 0.0F), 0U}, laid);
}

// --- [FIBERS]

static inline auto fiber_spread(const material_fiber fiber) -> float {
    const float squared = fiber.roughness * fiber.roughness;
    return 0.5F * squared * squared + fiber_scatter * fiber.disorder * fiber.disorder;
}

static inline auto spread_along(const float2 heading, const float2 lobes) -> float3 {
    const float3 outer(heading * heading, heading.x * heading.y);
    return lobes.x * outer + lobes.y * float3(outer.y, outer.x, -outer.z);
}

static inline auto yarn_averaged(const material_yarn yarn, const float3 dyed, const float2 heading, const float climb, const float compression, const float cover) -> Cloth_sample {
    const float2 slopes(climb * climb, yarn_round_slope * (1.0F - compression));
    const float grown = 1.0F + slopes.x + slopes.y;
    const float3 axis = metal::normalize(float3(heading, climb));
    const float3 color = metal::mix(metal::mix(dyed, yarn.fiber.blend.rgb, yarn.fiber.blend.a), yarn.core.rgb, 0.5F * metal::saturate(yarn.core.a));
    const float2 lobes = (slopes + float2(fiber_spread(yarn.fiber), yarn_bundle_slope)) / grown;
    return Cloth_sample{color, 1.0F, 0.0F, float3(0.0F, 0.0F, metal::rsqrt(grown)), spread_along(heading, lobes), axis * axis, axis.yxx * axis.zzy, yarn.fiber.ior, yarn.fiber.color.a, 1.0F, 0U} * cover;
}

static inline auto yarn_shaded(const material_yarn yarn, const Yarn_section section, const float3 dyed, const float pixel) -> Cloth_sample {
    const material_fiber fiber = yarn.fiber;
    const float girth = 0.5F * yarn.diameter * (yarn.plies > 1U ? 0.6F : 1.0F);
    const float2 lay = metal::normalize(float2(1.0F, math_tau * yarn.twist * girth));
    const float facing = metal::cos(section.turn);
    const float2 around(-section.drift / facing, 1.0F / facing);
    const float across = girth * (section.turn - math_tau * yarn.twist * section.path.along) * lay.x;
    const float along = section.path.along / lay.x;
    const float2 across_rate = (around - float2(math_tau * yarn.twist * girth, 0.0F)) * lay.x;
    const float2 along_rate(1.0F / lay.x, 0.0F);
    const uint key = pcg(uint3(section.path.key, section.ply, 11U)).x;

    constexpr float stretch = 24.0F;
    constexpr float step = 4.0F;
    constexpr float aspect = 60.0F;
    constexpr float sway_reach = 1.5F;
    constexpr float noise_deviation = 0.35F;
    constexpr float clumping = 0.35F;
    const auto single = [&](const uint layer, const Fiber_bundle held) {
        const float2 side = layer == 0U ? float2(1.0F, 0.0F) : float2(-0.6F, 0.37F);
        const float length = aspect * fiber.diameter;
        const Undulation sway = undulation(key + layer, along / length + side.y);
        const float lean = fiber.disorder * side.x;
        const float place = (across + lean * along) / fiber.diameter + sway_reach * sway.value.x * fiber.disorder;
        const float whole = metal::floor(place);
        const float t = 2.0F * (place - whole) - 1.0F;
        const float4 draw = unit_draws(pcg(uint4(key, as_type<uint>(int(whole)), layer, 5U)));
        const float dome = metal::sqrt(metal::max(1.0F - t * t, 0.04F));
        const float rise = fiber.diameter * (0.5F * dome + draw.x);
        const float2 slope = -t / dome * (across_rate + (lean + sway_reach * fiber.disorder * fiber.diameter * sway.slope.x / length) * along_rate);
        const Fiber_bundle next{rise, slope, 2.0F * draw.y - 1.0F, draw.z, 1.0F};
        return rise > held.rise ? next : held;
    };
    const float finest = noise_visibility(1.5F * pixel / (fiber.diameter * facing));
    const Fiber_bundle fine = finest > 0.0F ? fold(0U, 2U, 1U, Fiber_bundle{}, single) : Fiber_bundle{};
    const uint octaves = uint(metal::clamp(metal::ceil(metal::log(2.0F * girth / fiber.diameter) / metal::log(step)), 1.0F, 4.0F));
    const auto bundle = [&](const uint octave, const Fiber_bundle held) {
        const float width = fiber.diameter * metal::powr(step, float(octave + 1U));
        const float seen = noise_visibility(pixel / (width * facing));
        const auto drawn = [&]() -> Fiber_bundle {
            const float lean = fiber.disorder * ((octave & 1U) == 0U ? 0.7F : -0.5F);
            const auto noise = gradient_noise_slope(float2((across + lean * along) / width, along / (stretch * width)), key + octave);
            const float rise = seen * fiber.relief * width;
            const float2 slope = rise * (noise.x * (across_rate + lean * along_rate) / width + noise.y * along_rate / (stretch * width));
            return {held.rise + rise * noise.w, held.slope + slope, held.tone + seen * noise.w, held.rank, held.seen + seen};
        };
        return seen > 0.0F ? drawn() : held;
    };
    const Fiber_bundle bundles = fold(0U, octaves, 1U, Fiber_bundle{}, bundle);

    const float share = fiber.blend.a;
    const float clumped = metal::smoothstep(-0.12F, 0.12F, bundles.tone + normal_quantile(metal::clamp(share, 0.001F, 0.999F)) * noise_deviation);
    const float gathered = metal::mix(share, clumped, clumping * metal::saturate(bundles.seen) * float(share > 0.0F));
    const float mixed = metal::mix(gathered, float(fine.rank < gathered), finest);
    const float rubbed = metal::saturate(yarn.core.a * section.path.crest * facing * facing * metal::exp(0.5F * section.wander.value.w + 0.8F * bundles.tone));
    const float worn = metal::mix(rubbed, float(1.0F - fine.rank < rubbed), 0.7F * finest);
    const float tone = metal::exp(yarn.shade * section.wander.value.z + fiber.mottle * (1.6F * bundles.tone + finest * fine.tone));
    const float3 color = metal::mix(metal::mix(dyed, fiber.blend.rgb, mixed), yarn.core.rgb, worn * float(yarn.core.a > 0.0F)) * tone;

    const float2 slope = section.slope + bundles.slope + finest * fine.slope;
    const metal::float2x2 frame(section.path.heading, float2(-section.path.heading.y, section.path.heading.x));
    const float2 plane = frame * slope;
    const float3 normal = metal::normalize(float3(-plane, 1.0F));
    const float3 turned = metal::cross(float3(0.0F, 0.0F, 1.0F), section.axis);
    const float3 ringed = metal::normalize(turned) * facing - float3(0.0F, 0.0F, metal::sin(section.turn));
    const float3 lying = metal::normalize(section.axis * lay.x + ringed * lay.y);
    const float3 tangent(frame * lying.xy, lying.z);

    const float lengthwise = fiber_spread(fiber);
    const float3 lobe = spread_along(safe_normalize(tangent.xy), float2(lengthwise, metal::mix(yarn_bundle_slope, 0.5F * lengthwise, finest)));
    return {color, 1.0F, section.height + bundles.rise + finest * fine.rise, normal, float3(normal.xy * normal.xy, normal.x * normal.y) + lobe, tangent * tangent, tangent.yxx * tangent.zzy, fiber.ior, fiber.color.a, 1.0F, section.path.key};
}

// --- [CURVES]

template <typename Curve>
static inline auto yarn_swept(const material_yarn yarn, const Curve curve, const float2 point, const float2 range, const uint count, const float length, const float flatness, const uint key, const float pixel) -> Yarn_section {
    constexpr float outside = 64.0F;
    const float widening = metal::rsqrt(flatness);
    const auto risen = [&](const float t) {
        const float4 at = curve(t);
        const float radius = at.w * widening;
        const float squared = radius * radius - metal::length_squared(point - at.xy);
        return squared > 0.0F ? at.z + flatness * metal::sqrt(squared) : -outside * metal::sqrt(radius * radius - squared);
    };
    const float step = (range.y - range.x) / float(count);
    const float coarse = fold(0U, count + 1U, 1U, float2(-INFINITY, range.x), [&](const uint index, const float2 held) {
        const float t = range.x + step * float(index);
        const float level = risen(t);
        return level > held.x ? float2(level, t) : held;
    }).y;
    const float t = fold(1U, 5U, 1U, coarse, [&](const uint halving, const float middle) {
        const float reach = metal::ldexp(step, -int(halving));
        const float3 levels(risen(metal::max(middle - reach, range.x)), risen(middle), risen(metal::min(middle + reach, range.y)));
        return metal::clamp(levels.x > levels.y ? middle - reach : levels.z > levels.y ? middle + reach : middle, range.x, range.y);
    });
    const float nudge = 0.1F * step;
    const float4 center = curve(t);
    const float3 way = (curve(t + nudge).xyz - curve(t - nudge).xyz) / (2.0F * nudge);
    const float run = metal::length(way.xy);
    const float2 heading = run > FLT_MIN ? way.xy / run : float2(1.0F, 0.0F);
    const float along = length * t;
    const Undulation wander = yarn_wander(yarn, key, along);
    const float thickness = metal::exp(yarn.unevenness * wander.value.x) * (1.0F + yarn_slub(yarn, key, along).x);
    const float radius = center.w * widening * thickness;
    const float2 offset = point - center.xy;
    const float reached = metal::length(offset);
    const float2 inside = offset * metal::min(1.0F / radius, yarn_limb / metal::max(reached, FLT_MIN));
    const float dome = metal::sqrt(1.0F - metal::length_squared(inside));
    const float2 fall = -flatness * inside / dome;
    const float turn = metal::asin(heading.x * inside.y - heading.y * inside.x);
    const float facing = metal::cos(turn);

    const float count_plies = float(metal::max(yarn.plies, 1U));
    const float sector = math_tau / count_plies;
    const float2 share = yarn.plies > 1U ? float2(1.0F, ply_overlap * metal::sin(0.5F * sector)) / (1.0F + metal::sin(0.5F * sector)) : float2(0.0F, 1.0F);
    const float spun = turn - math_tau * yarn.ply_twist * along + math_tau * unit_draws(pcg(uint3(key, 7U, 0U))).x;
    const float ply = metal::round(spun / sector);
    const float2 lobe = bearing(spun - sector * ply);
    const float chord = metal::sqrt(share.y * share.y - share.x * share.x * lobe.y * lobe.y);
    const float whole = 1.0F / (share.x + share.y);
    const float groove = whole * (share.x * lobe.x + chord) - 1.0F;
    const float grade = -whole * share.x * lobe.y * (1.0F + share.x * lobe.x / chord);
    const float2 slope(metal::dot(fall, heading) - flatness * facing * radius * grade * math_tau * yarn.ply_twist, heading.x * fall.y - heading.y * fall.x + flatness * grade);

    const float climb = metal::clamp(way.z / metal::max(run, FLT_MIN), -8.0F, 8.0F);
    const Yarn_path path{along, turn * radius, heading, center.z, climb, flatness, 1.0F, key, 1.0F};
    return {path, wander, center.z + flatness * radius * dome * (1.0F + groove), slope, metal::saturate(0.5F + (radius - reached) / pixel), radius, turn, 0.0F, metal::normalize(float3(1.0F, 0.0F, climb)), uint(ply - count_plies * metal::floor(ply / count_plies))};
}

// --- [REPEATS]

static inline auto repeated_index(const float index, const float count) -> float { return count > 0.0F ? index - count * metal::floor(index / count) : index; }

static inline auto repeats_in(const float period, const float pitch, const float unit) -> float { return period > 0.0F ? unit * metal::max(metal::round(period / (pitch * unit)), 1.0F) : 0.0F; }

static inline auto fitted_pitch(const float period, const float pitch, const float count) -> float { return count > 0.0F ? period / count : pitch; }

// --- [LAYERS]

template <size_t Count>
static inline auto yarn_visible(const thread metal::array<Yarn_section, Count>& sections) -> metal::array<float, Count> {
    metal::array<float, Count> visible;
    each(0U, uint(Count), 1U, [&](const uint index) {
        visible[index] = fold(0U, uint(Count), 1U, sections[index].cover, [&](const uint other, const float light) {
            const bool above = sections[other].height > sections[index].height || (sections[other].height == sections[index].height && other < index);
            return other != index && above ? light * (1.0F - sections[other].cover) : light;
        });
    });
    return visible;
}

static inline auto clothed(const Surface_state held, const Cloth_sample sample, const float depth) -> Surface_state {
    const float share = 1.0F / metal::max(sample.cover, FLT_MIN);
    const float3 normal = sample.normal * share;
    const float2 slope = -normal.xy / metal::max(normal.z, 0.05F);
    const float3 power = sample.spread * share / metal::max(normal.z * normal.z, 0.05F);
    const float3 spread = float3(metal::max(power.xy - slope * slope, 0.0F), power.z - slope.x * slope.y);
    const float total = spread.x + spread.y;
    auto surface = held.surface;
    surface.base = float4(sample.cover > 0.0F ? metal::saturate(sample.color * share) : 1.0F, 1.0F);
    surface.diffuse_roughness = 1.0F;
    surface.roughness = sample.cover > 0.0F ? metal::sqrt(metal::sqrt(metal::saturate(total))) : 1.0F;
    surface.anisotropy = safe_div(float2(spread.x - spread.y, 2.0F * spread.z), float2(total));
    surface.ior = metal::max(sample.optics * share, 1.0F);
    surface.opacity = metal::saturate(sample.cover);
    surface.thin_wall = float(sample.passing > 0.0F);
    surface.subsurface = float4(surface.base.rgb, sample.passing * share);
    const bool solid = sample.cover > 0.0F;
    const float height = solid ? sample.height * share : -depth;
    return held.raised(Dual<2>(height, held.stock.differential(float3(slope, 0.0F)))).with<&Surface_state::surface, &Surface_state::element>(surface, sample.element);
}

inline auto material_hairs::operator()(const Surface_state held) const -> Surface_state {
    const auto loose = [&] {
        const Strand_sample sample = strands(straight_guide(held.stock, 0.0F));
        const float cover = metal::saturate(sample.coverage());
        auto fiber = held.surface;
        fiber.base = float4(metal::mix(held.surface.base.rgb, color.rgb, color.a), 1.0F);
        fiber.opacity = 1.0F;
        fiber.roughness = 0.5F;
        const float2 way = safe_normalize(sample.tangent);
        fiber.anisotropy = -0.7F * float2(way.x * way.x - way.y * way.y, 2.0F * way.x * way.y);
        auto surface = phase_mixed(held.surface, fiber, cover);
        surface.opacity = metal::mix(held.surface.opacity, 1.0F, cover);
        const Dual<2> rise(sample.height.value + cover * lift * sample.order * sample.order, sample.height.slope);
        return held.raised(rise).with<&Surface_state::surface>(roughened(surface, sample.spread, held.stock));
    };
    const Surface_state covered = strands.density > 0.0F ? loose() : held;
    auto napped = covered.surface;
    napped.fuzz = float4(metal::mix(held.surface.base.rgb, color.rgb, color.a), fuzz);
    napped.fuzz_roughness = metal::mix(0.2F, 1.0F, lie);
    return covered.with<&Surface_state::surface>(napped);
}

// --- [FINISHING]

inline auto material_fading::operator()(const Surface_state held) const -> Surface_state {
    const float crown = metal::exp(metal::min(held.coat.value / relief, 0.0F));
    const float dose = uneven(held, unevenness, reach, seed) * (exposure * held.surroundings.sky.w + rubbing * crown);
    const float3 bare = absorption_ratio(undyed.rgb);
    return redyed(held, [&](const float3 own) { return bare + (own - bare) * metal::exp(-dose); });
}

inline auto material_pilling::operator()(const Surface_state held) const -> Surface_state {
    const float2 place = held.stock.point.xy / spacing;
    const float2 first = metal::floor(place - 0.5F);
    const auto wound = [&](const uint index, const Surface_state below) {
        const float2 cell = first + float2(index & 1U, index >> 1U);
        const float4 draw = unit_draws(pcg(uint4(as_type<uint2>(int2(cell)), seed, 1U)));
        const float4 form = unit_draws(pcg(uint4(as_type<uint2>(int2(cell)), seed, 2U)));
        const float radius = 0.5F * size * metal::mix(0.25F, 1.0F, form.x * form.x);
        const float2 offset = rotation(math_tau * form.y) * ((place - cell - draw.xy) * spacing) / float2(1.0F, 0.6F + 0.4F * form.z);
        const float lump = 1.0F + 0.35F * gradient_noise(offset / radius + 9.0F * draw.xy, seed + 3U);
        const float t = metal::length(offset) / (radius * lump);
        const auto ball = [&] {
            const float dome = metal::sqrt(1.0F - 0.96F * t * t);
            const float2 slope = -2.0F * height * offset / (radius * dome);
            const float wind = noise_visibility(held.stock.footprint() / (3.0F * fiber));
            const auto noise = gradient_noise_slope(float3(offset, radius * dome) / (3.0F * fiber), seed + 5U);
            const float cover = metal::smoothstep(1.0F, 0.8F, t);
            const float kept = metal::mix(1.0F, (1.0F - pale) * metal::exp(wind * noise.w), cover);
            const Surface_state pill = redyed(below, [&](const float3 own) { return own * kept; });
            return pill.raised(Dual<2>(cover * 2.0F * height * radius * dome, cover * held.stock.differential(float3(slope + 0.5F * wind * noise.xy, 0.0F))));
        };
        return draw.z < share && t < 1.0F ? ball() : below;
    };
    return fold(0U, 4U, 1U, held, wound);
}

inline auto material_folds::operator()(const Surface_state held) const -> Surface_state {
    const Strand_sample sample = lines(straight_guide(held.stock, 0.0F));
    const Surface_state worn = redyed(held, [&](const float3 own) { return own * (1.0F - wear * metal::saturate(sample.height.value / metal::max(metal::abs(lines.depth), FLT_MIN))); });
    return worn.raised(sample.height).with<&Surface_state::surface>(roughened(worn.surface, sample.spread, held.stock));
}

inline auto material_stain::operator()(const Surface_state held) const -> Surface_state {
    const float2 place = held.stock.point.xy / spacing;
    const float2 first = metal::floor(place - 0.5F);
    const auto spilled = [&](const uint index, const float sum) {
        const float2 cell = first + float2(index & 1U, index >> 1U);
        const float4 draw = unit_draws(pcg(uint4(as_type<uint2>(int2(cell)), seed, 1U)));
        const float radius = size * metal::mix(0.3F, 1.0F, draw.z * draw.z);
        const float2 offset = (place - cell - draw.xy) * spacing;
        const float stray = gradient_noise(offset / (0.7F * radius) + 7.0F * draw.xy, seed + 1U) + 0.4F * gradient_noise(offset / (0.15F * radius), seed + 2U);
        const float inside = radius * (1.0F + raggedness * stray) - metal::length(offset);
        const float edge = metal::max(0.15F * rim, held.stock.footprint());
        return sum + metal::smoothstep(-edge, edge, inside) * (strength + tide * metal::exp(-metal::max(inside, 0.0F) / rim));
    };
    const float3 left = fold(0U, 4U, 1U, 0.0F, spilled) * absorption_ratio(color.rgb);
    return redyed(held, [&](const float3 own) { return own + left; });
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_hairs material_hairs_lint = {.strands = {.length = 0.005F, .length_spread = 1.5F, .width = 0.00002F, .width_spread = 0.5F, .depth = 0.00001F, .curvature_spread = 900.0F, .orientation_spread = 3.1416F, .density = 0.004F, .density_spread = 1.5F, .taper = 0.1F, .seed = 11U}, .color = {0.7F, 0.69F, 0.66F, 0.8F}, .lift = 0.0004F, .fuzz = 0.04F, .lie = 0.6F};
PRESET material_fading material_fading_washed = {.undyed = {0.62F, 0.60F, 0.54F, 1.0F}, .exposure = 0.7F, .rubbing = 1.4F, .relief = 0.00012F, .unevenness = 0.3F, .reach = 0.05F, .seed = 1U};
PRESET material_fading material_fading_sunlit = {.undyed = {0.62F, 0.58F, 0.48F, 1.0F}, .exposure = 1.5F, .rubbing = 0.1F, .relief = 0.0002F, .unevenness = 0.35F, .reach = 0.6F, .seed = 2U};
PRESET material_pilling material_pilling_worn = {.spacing = 0.006F, .share = 0.45F, .size = 0.0022F, .height = 0.4F, .fiber = 0.00002F, .pale = 0.15F, .seed = 1U};
PRESET material_folds material_folds_crumpled = {.lines = {.length = 0.05F, .length_spread = 1.0F, .width = 0.004F, .width_spread = 1.0F, .depth = 0.0006F, .depth_spread = 1.0F, .curvature_spread = 6.0F, .orientation_spread = 3.1416F, .density = 0.35F, .density_spread = 1.0F, .taper = 1.0F, .seed = 4U}, .wear = 0.12F};
PRESET material_folds material_folds_curtain = {.lines = {.length = 3.0F, .length_spread = 0.5F, .width = 0.16F, .width_spread = 0.6F, .depth = 0.035F, .depth_spread = 0.5F, .curvature_spread = 0.05F, .orientation = 1.5708F, .orientation_spread = 0.03F, .density = 1.6F, .density_spread = 0.4F, .taper = 0.6F, .seed = 5U}};
PRESET material_stain material_stain_coffee = {.color = {0.34F, 0.17F, 0.06F, 1.0F}, .spacing = 0.12F, .size = 0.035F, .strength = 0.25F, .tide = 0.7F, .rim = 0.0012F, .raggedness = 0.18F, .seed = 6U};
