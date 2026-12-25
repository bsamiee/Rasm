#pragma once

#include "../../shading/primitives.h"
#include "../stage.h"
#include "../structure/strands.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_yarn_plies = 8 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_fiber {
    float diameter PARAMETER(parameter_unit_meter, 0.000001F, 0.001F, "Diameter of a fiber") USUAL(0.00001F, 0.00005F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness along a fiber: filament silk low, scaled wool high") USUAL(0.2F, 0.6F);
    float ior PARAMETER(parameter_unit_one, 1.0F, 2.5F, "Refractive index") USUAL(1.46F, 1.64F);
    float passing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light one layer of yarn lets through") USUAL(0.0F, 0.5F);
    float disorder PARAMETER(parameter_unit_radian, 0.0F, 1.5F, "Angle fibers of a bundle cross each other at, 0 for combed filament") USUAL(0.02F, 0.4F);
    float mottle PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of tone between bundles of fibers") USUAL(0.02F, 0.2F);
    float relief PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height of a bundle over its width") USUAL(0.05F, 0.3F);
    float clumping PARAMETER(parameter_unit_one, 0.0F, 0.95F, "How far fibers cling together, dyes blending evenly and the outline a haze at 0, both parting into tufts near 1") USUAL(0.5F, 0.9F);
    float tuft PARAMETER(parameter_unit_one, 1.0F, 100.0F, "Fibers side by side in a tuft that leaves the outline") USUAL(2.0F, 10.0F);
    float run PARAMETER(parameter_unit_one, 1.0F, 10000.0F, "Length a fiber or a tuft holds its course over, in its own widths") USUAL(20.0F, 200.0F);
    float roundness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How round a fiber shows between its neighbors, pressed filament low, a fiber alone 1") USUAL(0.3F, 0.8F);
} material_fiber;

typedef struct material_yarn {
    packed_float3 color COLOR("Color of a mass of the fibers, linear Rec.709");
    packed_float3 blend COLOR("Color of a second fiber spun among them");
    float blend_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that second fiber");
    packed_float3 core COLOR("Color of the fibers dye never reached");
    float core_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a crest wear laid bare down to them");
    material_fiber fiber;
    float diameter PARAMETER(parameter_unit_meter, 0.00001F, 0.05F, "Mean diameter of the round, unpressed yarn") USUAL(0.0001F, 0.003F);
    uint32_t plies PARAMETER(parameter_unit_one, 0, 8, "Strands twisted into the yarn, a single one below 2");
    float ply_press PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far plies flatten against each other, round and touching at 0") USUAL(0.1F, 0.5F);
    float ply_twist PARAMETER(parameter_unit_per_meter, -5000.0F, 5000.0F, "Turns of the plies about each other, Z-twist above 0") USUAL(-800.0F, 800.0F);
    float twist PARAMETER(parameter_unit_per_meter, -5000.0F, 5000.0F, "Turns of the fibers about their ply, Z-twist above 0") USUAL(-1200.0F, 1200.0F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of thickness over its mean") USUAL(0.02F, 0.3F);
    float reach PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Length over which thickness changes") USUAL(0.005F, 0.05F);
    float drift PARAMETER(parameter_unit_one, 1.0F, 100.0F, "Length of the slower changes under those, over that length") USUAL(3.0F, 10.0F);
    float slubs PARAMETER(parameter_unit_per_meter, 0.0F, 1000.0F, "Thick places per meter") USUAL(0.0F, 30.0F);
    float slub_length PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Length of a thick place") USUAL(0.003F, 0.05F);
    float slub_swell PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Thickness a thick place gains over the mean") USUAL(0.3F, 1.5F);
    packed_float3 slub_color COLOR("Color of the fibers a thick place is spun from");
    float slub_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of those fibers in the middle of a thick place, as in tweed with flecks");
    float looseness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the radius that is loose fiber, which frays the outline and hides the plies") USUAL(0.02F, 0.4F);
    float shade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of tone between one yarn and the next, and along each") USUAL(0.0F, 0.2F);
    float wander PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of a yarn's place over its diameter") USUAL(0.0F, 0.2F);
} material_yarn;

typedef struct ROLE(finish, 0.05F) material_hairs {
    material_strands strands MEANING("Loose fibers over the cloth");
    material_fiber fiber;
    packed_float3 color COLOR("Color of a loose fiber, linear Rec.709");
    float paling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that color against the color of the cloth under it");
    float lift PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Height the farthest loose fiber stands at") USUAL(0.0F, 0.002F);
    float fuzz PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the cloth under fibers too fine to see one by one") USUAL(0.0F, 0.4F);
    float lie PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How flat those fibers lie, upright at 0") USUAL(0.3F, 0.8F);
    float curl PARAMETER(parameter_unit_per_meter, 0.0F, 10000.0F, "Curvature a loose fiber winds through along its length") USUAL(300.0F, 2000.0F);
    STAGE
} material_hairs;

#ifdef __METAL_VERSION__

#include "../../shading/gradient_noise.h"
#include "../../shading/microflake.h"

static inline auto laid_in(const Surface_state ground, const Surface_state fibers) -> Surface_state {
    const float share = fibers.surface.opacity;
    const auto surface =
        with<&metal_surface_properties::opacity>(phase_mixed(ground.surface, with<&metal_surface_properties::opacity>(fibers.surface, 1.0F), share), metal::mix(ground.surface.opacity, 1.0F, share));
    return fibers.with<&Surface_state::surface, &Surface_state::height, &Surface_state::coat, &Surface_state::element>(
        surface, mix(ground.height, fibers.height, share), mix(ground.coat, fibers.coat, share), share > 0.5F ? fibers.element : ground.element);
}

struct Cloth_sample {
    float3 color;
    float3 normal;
    float3 power;
    float cover;
    float height;
    float passing;
    float ior;
    float lead;
    uint element;

    friend auto operator+(const Cloth_sample a, const Cloth_sample b) -> Cloth_sample {
        return {
            .color = a.color + b.color,
            .normal = a.normal + b.normal,
            .power = a.power + b.power,
            .cover = a.cover + b.cover,
            .height = a.height + b.height,
            .passing = a.passing + b.passing,
            .ior = a.ior + b.ior,
            .lead = metal::max(a.lead, b.lead),
            .element = b.lead > a.lead ? b.element : a.element
        };
    }

    friend auto operator*(const Cloth_sample a, const float weight) -> Cloth_sample {
        return {
            .color = a.color * weight,
            .normal = a.normal * weight,
            .power = a.power * weight,
            .cover = a.cover * weight,
            .height = a.height * weight,
            .passing = a.passing * weight,
            .ior = a.ior * weight,
            .lead = a.lead * weight,
            .element = a.element
        };
    }

    static auto lying(const material_fiber fiber, const float3 color, const float3 tangent, const float3 normal, const float height, const float packing, const uint element) -> Cloth_sample {
        const float loose = metal::min(fiber.disorder * fiber.disorder, 1.0F);
        const float alpha = metal::clamp(fiber.roughness * fiber.roughness, shading::slimmest_fiber * shading::slimmest_fiber, 1.0F);
        const float slender = 1.0F - alpha * alpha;
        const float even = 1.0F - slender * loose / 3.0F;
        const float drawn_out = slender * (1.0F - loose);
        const float2 along = normal.z * tangent.xy - tangent.z * normal.xy;
        const float3 leaned(normal.xy * normal.xy, normal.x * normal.y);
        const float3 lobe = even * (leaned + normal.z * normal.z * float3(1.0F, 1.0F, 0.0F)) - drawn_out * float3(along * along, along.x * along.y);
        const float3 power = leaned + lobe * (packing / metal::max(even - drawn_out * tangent.z * tangent.z, packing * (lobe.x + lobe.y)));
        return {.color = color, .normal = normal, .power = power, .cover = 1.0F, .height = height, .passing = fiber.passing, .ior = fiber.ior, .lead = 1.0F, .element = element};
    }

    auto resolved() const -> Cloth_sample { return *this * (1.0F / metal::max(cover, FLT_MIN)); }

    auto slope() const -> float2 { return safe_div(-normal.xy, float2(normal.z)); }

    auto lit(const metal_surface_properties beneath) const -> metal_surface_properties {
        const Cloth_sample mean = resolved();
        const float2 lean = mean.slope();
        const float upright = safe_div(1.0F, mean.normal.z);
        const float3 hidden = mean.power * upright * upright - float3(lean * lean, lean.x * lean.y);
        const float total = hidden.x + hidden.y;
        const float3 body = metal::saturate(mean.color);
        return with<&metal_surface_properties::base,
            &metal_surface_properties::diffuse_roughness,
            &metal_surface_properties::roughness,
            &metal_surface_properties::anisotropy,
            &metal_surface_properties::ior,
            &metal_surface_properties::opacity,
            &metal_surface_properties::thin_wall,
            &metal_surface_properties::subsurface>(beneath,
            float4(body, 1.0F),
            1.0F,
            metal::sqrt(metal::sqrt(metal::saturate(total))),
            safe_div(float2(hidden.x - hidden.y, 2.0F * hidden.z), float2(total)),
            mean.ior,
            metal::saturate(cover),
            float(mean.passing > 0.0F),
            float4(body, mean.passing));
    }

    auto over(const Surface_state held, const float depth, const metal_surface_properties surface) const -> Surface_state {
        const Dual<2> rise(cover > 0.0F ? height / cover : -depth, held.stock.differential(float3(slope(), 0.0F)));
        return held.raised(rise).with<&Surface_state::surface, &Surface_state::element>(surface, element);
    }

    auto over(const Surface_state held, const float depth) const -> Surface_state { return over(held, depth, lit(held.surface)); }

    auto bedded(const Surface_state ground) const -> Surface_state { return laid_in(ground, over(ground, 0.0F)); }
};

struct Crossed_sample {
    Cloth_sample first;
    Cloth_sample second;

    friend auto operator+(const Crossed_sample a, const Crossed_sample b) -> Crossed_sample { return {a.first + b.first, a.second + b.second}; }

    friend auto operator*(const Crossed_sample a, const float weight) -> Crossed_sample { return {a.first * weight, a.second * weight}; }

    auto over(const Surface_state held, const float depth) const -> Surface_state {
        const Cloth_sample whole = first + second;
        const auto crossed = [&] {
            const auto one = [&](const Cloth_sample system) { return with<&metal_surface_properties::opacity>(system.lit(held.surface), 1.0F); };
            return with<&metal_surface_properties::opacity>(phase_mixed(one(first), one(second), second.cover / whole.cover), metal::saturate(whole.cover));
        };
        return whole.over(held, depth, metal::min(first.cover, second.cover) > 0.0F ? crossed() : whole.lit(held.surface));
    }
};

struct Yarn_irregularity {
    static constexpr constant float steepness = 1.9097F;

    float4 value;
    float4 slope;

    static auto drawn(const uint key, const float at) -> Yarn_irregularity {
        constexpr float deviation = 0.51106F;
        const float whole = metal::floor(at);
        const float local = at - whole;
        const uint cell = as_type<uint>(int(whole));
        const auto draw = [&](const uint corner) { return (2.0F * unit_draws(pcg(uint4(key, cell + corner, 0U, 1U))) - 1.0F) / deviation; };
        const float4 first = draw(0U);
        const float4 rise = draw(1U) - first;
        const float rest = local * (1.0F - local);
        return {first + rise * smootherstep(local), rise * (30.0F * rest * rest)};
    }
};

struct Yarn_path {
    float along;
    float2 offset;
    float2 heading;
    float lift;
    float climb = 0.0F;
    float flatness;
    float radius;
    float crest = 1.0F;
    uint key;
    float widening = 0.0F;

    auto top() const -> float {
        const float inside = radius * radius / flatness - metal::length_squared(offset);
        return inside > 0.0F ? lift + flatness * metal::sqrt(inside) : -INFINITY;
    }
};

struct Yarn_section {
    Yarn_path path;
    float4 wander;
    float height;
    float2 slope;
    float cover;
    float2 place;
    metal::float2x2 rates;
    float3 tangent;
    float facing;
    uint key;
    float slub;
};

struct Fiber_bundle {
    float rise;
    float2 slope;
    float tone;
    float rank;
};

struct Lattice_repeat {
    float2 count;
    float2 pitch;

    static auto fitted(const float2 period, const float2 pitch, const float2 unit) -> Lattice_repeat {
        const float2 count = metal::select(float2(0.0F), unit * metal::max(metal::round(period / (pitch * unit)), 1.0F), period > 0.0F);
        return {count, metal::select(pitch, period / metal::max(count, 1.0F), count > 0.0F)};
    }

    auto wrapped(const float2 index) const -> float2 { return metal::select(index, index - count * metal::floor(index / metal::max(count, 1.0F)), count > 0.0F); }

    auto key(const float2 index, const uint field, const uint stream) const -> uint4 { return pcg(uint4(as_type<uint2>(int2(wrapped(index))), field, stream)); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SECTIONS]

static inline auto limb(const float width) -> float { return metal::sqrt(1.0F - 8.0F / 9.0F * metal::saturate(width)); }

static inline auto yarn_slub(const material_yarn yarn, const uint key, const float along) -> float3 {
    const float cell = metal::max(1.0F / yarn.slubs, 2.0F * yarn.slub_length);
    const float place = along / cell;
    const float first = metal::floor(place - 0.5F);
    return fold(Steps<2U>(yarn.slubs * yarn.slub_length > 0.0F ? 2U : 0U), float3(0.0F), [&](const uint index, const float3 held) {
        const float site = first + float(index);
        const float4 draw = unit_draws(pcg(uint4(key, as_type<uint>(int(site)), 0U, 2U)));
        const float reach = yarn.slub_length * (0.5F + draw.z);
        const float t = metal::clamp((place - site - draw.x) * cell / reach, -1.0F, 1.0F);
        const float s = 1.0F - t * t;
        return held + float(draw.y < cell * yarn.slubs) * float3(2.0F * draw.w * yarn.slub_swell * float2(s * s, -4.0F * t * s / reach), s);
    });
}

static inline auto ply_radius(const material_yarn yarn) -> float {
    const float girth = (1.0F + yarn.ply_press) * metal::sin(M_PI_F / float(metal::max(yarn.plies, 2U)));
    return yarn.plies > 1U ? girth / (1.0F + girth) : 1.0F;
}

static inline auto yarn_section(const material_yarn yarn, const Yarn_path path, const float pixel) -> Yarn_section {
    const Yarn_irregularity near = Yarn_irregularity::drawn(path.key, path.along / yarn.reach);
    const Yarn_irregularity far = Yarn_irregularity::drawn(pcg(uint3(path.key, 1U, 0U)).x, path.along / (yarn.drift * yarn.reach));
    const float4 wander = M_SQRT1_2_F * (near.value + far.value);
    const float3 slub = yarn_slub(yarn, path.key, path.along);
    const float thickness = metal::exp(yarn.unevenness * wander.x) * (1.0F + slub.x);
    const float radius = path.radius * thickness * metal::rsqrt(path.flatness);
    const float2 offset = path.offset - float2(0.0F, yarn.wander * yarn.diameter * wander.y);
    const float reached = metal::length(offset);
    const float fringe = metal::max(yarn.looseness * radius, pixel);

    const auto spun = [&]() -> Yarn_section {
        const float grade = yarn.unevenness * M_SQRT1_2_F * (near.slope.x + far.slope.x / yarn.drift) / yarn.reach + slub.y / (1.0F + slub.x);
        const float squash = path.flatness * metal::rsqrt(thickness);
        const float2 inside = offset * metal::min(1.0F / radius, limb(fringe / radius) / metal::max(reached, FLT_MIN));
        const float dome = metal::sqrt(1.0F - metal::length_squared(inside));
        const float facing = metal::sqrt(1.0F - inside.y * inside.y);

        const float plies = float(metal::clamp(yarn.plies, 1U, uint(material_yarn_plies)));
        const float sector = math_tau / plies;
        const float ply = ply_radius(yarn);
        const float start = plies > 1.0F ? math_tau * unit_draws(pcg(uint3(path.key, 2U, 0U))).x : 0.0F;
        const float angle = metal::asin(inside.y) - math_tau * yarn.ply_twist * path.along + start;
        const float strand = metal::round(angle / sector);
        const float turn = angle - sector * strand;
        const float2 lobe = (1.0F - ply) * bearing(turn);
        const float chord = metal::sqrt(metal::max(ply * ply - lobe.y * lobe.y, FLT_EPSILON));
        const float opening = 1.0F + lobe.x / chord;
        const float outline = metal::mix(lobe.x + chord, 1.0F, yarn.looseness);
        const float groove = (yarn.looseness - 1.0F) * lobe.y * opening;

        const float girth = radius * ply;
        const float winding = math_tau * (yarn.ply_twist * radius + yarn.twist * girth) * facing;
        const float leaning = math_tau * yarn.twist * girth;
        const float lay = metal::rsqrt(1.0F + leaning * leaning);
        const float swelling = dome * (0.5F * grade + path.widening) + inside.y * inside.y / dome * (grade + path.widening);
        const float2 slope(
            path.climb + squash * (radius * (outline * swelling - math_tau * yarn.ply_twist * facing * groove) - inside.x * outline / dome), squash * (groove - inside.y * outline / dome));

        const float ramp_deviation = metal::rsqrt(20.0F);
        const float tufted = yarn.fiber.tuft * yarn.fiber.diameter;
        const float parted = yarn.fiber.clumping * noise_visibility(pixel / tufted) * float(yarn.looseness > 0.0F);
        const auto strayed = [&] {
            return ramp_deviation / noise_deviation * gradient_noise(path.key)(float2(offset.y + yarn.fiber.disorder * path.along, path.along / yarn.fiber.run) / tufted).value;
        };
        const float stray = parted > 0.0F ? parted * strayed() : 0.0F;
        return {
            path,
            wander,
            path.lift + squash * radius * dome * outline,
            slope,
            metal::smoothstep(0.0F, 1.0F, 0.5F + ((radius * outline - reached) / fringe + stray) * metal::rsqrt(1.0F - parted * parted)),
            float2(girth * lay * (turn + metal::asin(metal::clamp(lobe.y / ply, -1.0F, 1.0F)) - math_tau * yarn.twist * path.along), path.along / lay),
            metal::float2x2(girth * lay * float2(-math_tau * (yarn.twist + opening * yarn.ply_twist), opening / (radius * facing)), float2(1.0F / lay, 0.0F)),
            metal::normalize(float3(1.0F, winding, slope.x + slope.y * winding)),
            facing,
            pcg(uint3(path.key, as_type<uint>(int(strand - plies * metal::floor(strand / plies))), 3U)).x,
            metal::saturate(slub.z)
        };
    };
    return reached < radius + fringe ? spun() : Yarn_section{};
}

template <uint Count, typename Curve>
static inline auto yarn_highest(const Curve curve, const float2 point, const float2 range, const float length, const float flatness, const uint key) -> Yarn_path {
    constexpr float outside = 64.0F;
    const auto risen = [&](const float t) {
        const float4 at = curve(t);
        const float squared = at.w * at.w / flatness - metal::length_squared(point - at.xy);
        return squared > 0.0F ? at.z + flatness * metal::sqrt(squared) : -outside * metal::sqrt(-squared);
    };
    const float step = (range.y - range.x) / float(Count);
    const float coarse = fold(Steps<Count + 1U>(), float2(-INFINITY, range.x), [&](const uint index, const float2 held) {
        const float t = range.x + step * float(index);
        const float level = risen(t);
        return level > held.x ? float2(level, t) : held;
    }).y;
    const float t = fold(Steps<3U>(), coarse, [&](const uint round, const float middle) {
        const float reach = metal::ldexp(step, -int(2U * round + 1U));
        const float3 levels(risen(middle - reach), risen(middle), risen(middle + reach));
        const float bend = levels.x + levels.z - 2.0F * levels.y;
        const float peak = bend < 0.0F ? 0.5F * (levels.x - levels.z) / bend : metal::sign(levels.z - levels.x);
        return metal::clamp(middle + reach * metal::clamp(peak, -1.0F, 1.0F), range.x, range.y);
    });
    const float4 center = curve(t);
    const float2 way = curve(t + 0.125F * step).xy - curve(t - 0.125F * step).xy;
    const float2 heading = metal::length_squared(way) > 0.0F ? metal::normalize(way) : float2(1.0F, 0.0F);
    return {.along = length * t, .offset = (point - center.xy) * rotation(heading), .heading = heading, .lift = center.z, .flatness = flatness, .radius = center.w, .key = key};
}

// --- [FIBERS]

static inline auto fibers_seen(const material_fiber fiber, const Yarn_section section, const float width) -> Fiber_bundle {
    const float length = fiber.run * fiber.diameter;
    const float bend = fiber.disorder / Yarn_irregularity::steepness;
    return fold(Steps<2U>(), Fiber_bundle{}, [&](const uint layer, const Fiber_bundle held) {
        const Yarn_irregularity sway = Yarn_irregularity::drawn(section.key + layer, section.place.y / length);
        const float side = 1.0F - 2.0F * float(layer);
        const float place = (section.place.x + side * fiber.disorder * section.place.y) / fiber.diameter + bend * fiber.run * sway.value.x;
        const float whole = metal::floor(place);
        const float t = (2.0F * (place - whole) - 1.0F) * limb(2.0F * width);
        const float4 draw = unit_draws(pcg(uint4(section.key, as_type<uint>(int(whole)), layer, 5U)));
        const float dome = metal::sqrt(1.0F - t * t);
        const float rise = fiber.diameter * (0.5F * fiber.roundness * dome + draw.x);
        return rise > held.rise ? Fiber_bundle{rise, -fiber.roundness * t / dome * (section.rates[0] + (side * fiber.disorder + bend * sway.slope.x) * section.rates[1]), 2.0F * draw.y - 1.0F, draw.z}
                                : held;
    });
}

static inline auto yarn_shaded(const material_yarn yarn, const Yarn_section section, const float3 dyed, const float pixel) -> Cloth_sample {
    constexpr uint most = 4U;
    constexpr float growth = 4.0F;
    const material_fiber fiber = yarn.fiber;
    const float squeezed = pixel * metal::length(section.rates[0]) / fiber.diameter;
    const float finest = noise_visibility(squeezed);
    const Fiber_bundle fine = finest > 0.0F ? fibers_seen(fiber, section, squeezed) : Fiber_bundle{};

    const float octaves = metal::clamp(metal::ceil(metal::log2(2.0F * section.path.radius / fiber.diameter) / metal::log2(growth)), 1.0F, float(most));
    const float share = 1.0F / (octaves * noise_deviation * noise_deviation);
    const Fiber_bundle bundles = fold(Steps<most>(octaves), Fiber_bundle{}, [&](const uint octave, const Fiber_bundle held) {
        const float wide = metal::powr(growth, float(octave + 1U));
        const auto drawn = [&]() -> Fiber_bundle {
            const float lean = fiber.disorder * (1.0F - 2.0F * float(octave & 1U));
            const Dual<2> noise = gradient_noise(section.key + octave)(float2(section.place.x + lean * section.place.y, section.place.y / fiber.run) / (wide * fiber.diameter),
                metal::float2x2(squeezed / wide, 0.0F, 0.0F, pixel / (fiber.run * wide * fiber.diameter)));
            return {
                held.rise + fiber.relief * wide * fiber.diameter * noise.value,
                held.slope + fiber.relief * (noise.slope.x * (section.rates[0] + lean * section.rates[1]) + noise.slope.y / fiber.run * section.rates[1]),
                held.tone + metal::sqrt(share) * noise.value,
                held.rank + 1.0F / octaves - share * noise.variance
            };
        };
        return squeezed < 2.0F * wide ? drawn() : held;
    });

    const auto gathered = [&](const float amount) {
        const auto among = [&] {
            return normal_survival(
                (normal_quantile(1.0F - metal::min(amount, 1.0F)) - fiber.clumping * bundles.tone) * metal::rsqrt(1.0F - fiber.clumping * fiber.clumping * metal::saturate(bundles.rank)));
        };
        const float parts = amount > 0.0F ? among() : 0.0F;
        return metal::mix(parts, float(fine.rank < parts), finest);
    };
    const float rubbed = yarn.core_share * section.path.crest * section.facing * section.facing;
    const float3 spun = metal::mix(metal::mix(dyed, float3(yarn.blend), gathered(yarn.blend_share)), float3(yarn.slub_color), gathered(yarn.slub_share * section.slub));
    const float3 mixed = metal::mix(spun, float3(yarn.core), gathered(rubbed));
    const float3 color = mixed * metal::exp(yarn.shade * section.wander.z + fiber.mottle * (bundles.tone + finest * fine.tone));

    const metal::float2x2 frame = rotation(section.path.heading);
    const float3 normal = metal::normalize(float3(-(frame * (section.slope + bundles.slope + finest * fine.slope)), 1.0F));
    const float packing = 0.5F * fiber.roundness * fiber.roundness * metal::max(1.0F - finest, fiber.roughness * fiber.roughness);
    return Cloth_sample::lying(fiber, color, float3(frame * section.tangent.xy, section.tangent.z), normal, section.height + bundles.rise + finest * fine.rise, packing, section.path.key);
}

static inline auto yarn_averaged(const material_yarn yarn, const float3 dyed, const float2 heading, const float climb, const float compression) -> Cloth_sample {
    constexpr float crowned = 2.0F / 3.0F;
    const float2 aside(-heading.y, heading.x);
    const float lay = 0.25F * M_PI_F * M_PI_F * yarn.diameter * (yarn.ply_twist + yarn.twist * ply_radius(yarn));
    const float rounded = 0.5F * (1.0F - compression) * (1.0F - compression);
    const float thick = crowned * metal::min(2.0F * yarn.slubs * yarn.slub_length, 1.0F) * yarn.slub_share;
    const float3 spun = metal::mix(metal::mix(dyed, float3(yarn.blend), yarn.blend_share), float3(yarn.slub_color), thick);
    const float3 color = metal::mix(spun, float3(yarn.core), crowned * metal::saturate(yarn.core_share));
    const Cloth_sample level =
        Cloth_sample::lying(yarn.fiber, color, metal::normalize(float3(heading + lay * aside, 0.0F)), float3(0.0F, 0.0F, 1.0F), 0.0F, 0.5F * yarn.fiber.roundness * yarn.fiber.roundness, 0U);
    return with<&Cloth_sample::power>(level, level.power + float3(rounded * aside * aside + climb * climb * heading * heading, rounded * aside.x * aside.y + climb * climb * heading.x * heading.y));
}

// --- [LAYERS]

template <size_t Count, typename Shade>
static inline auto yarn_layered(const metal::array<Yarn_section, Count> sections, const Shade shade) -> decltype(shade(0U)) {
    constexpr float least = 0x1p-9F;
    return fold(Steps<uint(Count)>(), decltype(shade(0U)){}, [&](const uint index, const decltype(shade(0U)) sum) {
        const float light = fold(Steps<uint(Count)>(), sections[index].cover, [&](const uint other, const float held) {
            const bool above = sections[other].height > sections[index].height || (sections[other].height == sections[index].height && other < index);
            return other != index && above ? held * (1.0F - sections[other].cover) : held;
        });
        return light > least ? sum + shade(index) * light : sum;
    });
}

template <uint Finest, typename Near, typename Far>
static inline auto cloth_sampled(const Surface_location at, const float feature, const Near near, const Far far) -> decltype(far(0.0F)) {
    constexpr float resolved = 0.4F;
    const float width = at.footprint();
    const float wanted = width / (resolved * feature);
    const float side = metal::clamp(metal::ceil(wanted), 1.0F, float(Finest));
    const float distance = metal::smoothstep(0.7F, 1.0F, wanted / float(Finest));
    const auto close = [&] {
        return fold(Steps<Finest * Finest>(side * side), decltype(far(0.0F)){}, [&](const uint tap, const decltype(far(0.0F)) sum) {
            const float2 shift = (float2(float(tap % uint(side)), float(tap / uint(side))) + 0.5F) / side - 0.5F;
            return sum + near(at.point.xy + at.dx.xy * shift.x + at.dy.xy * shift.y, width / side);
        }) * ((1.0F - distance) / (side * side));
    };
    const auto seen = distance < 1.0F ? close() : decltype(far(0.0F)){};
    return distance > 0.0F ? seen + far(width) * distance : seen;
}

// --- [HAIRS]

inline auto material_hairs::operator()(const Surface_state held) const -> Surface_state {
    const auto loose = [&] {
        const float span = 2.0F * strands.length;
        const float2 point = held.stock.point.xy / span;
        const auto wound = [&](const uint axis) -> Dual<2> {
            constexpr float bending = 9.0F;
            const Dual<2> noise = gradient_noise(branch(strands.seed, axis))(point) * (curl * span * span / bending);
            return {noise.value, held.stock.differential(float3(noise.slope / span, 0.0F))};
        };
        const Strand_guide combed = straight_guide(held.stock, 0.0F);
        const Strand_sample sample = strands(Strand_guide{combed.along + wound(1U), combed.across + wound(2U), false});
        const float cover = metal::saturate(sample.coverage());
        const Cloth_sample laid = Cloth_sample::lying(fiber,
            metal::mix(held.surface.base.rgb, float3(color), paling),
            float3(safe_normalize(sample.tangent), 0.0F),
            float3(0.0F, 0.0F, 1.0F),
            0.0F,
            0.5F * fiber.roundness * fiber.roundness,
            0U);
        const auto surface = with<&metal_surface_properties::opacity>(phase_mixed(held.surface, laid.lit(held.surface), cover), metal::mix(held.surface.opacity, 1.0F, cover));
        const Dual<2> rise(sample.height.value + cover * lift * sample.order * sample.order, sample.height.slope);
        return held.raised(rise).with<&Surface_state::surface>(roughened(surface, sample.spread, held.stock));
    };
    const Surface_state covered = strands.density * strands.length * strands.width > 0.0F ? loose() : held;
    return covered.with<&Surface_state::surface>(
        with<&metal_surface_properties::fuzz, &metal_surface_properties::fuzz_roughness>(covered.surface, float4(metal::mix(held.surface.base.rgb, float3(color), paling), fuzz), lie));
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_fiber material_fiber_cotton = {.diameter = 0.0000179F, .roughness = 0.3F, .ior = 1.549F, .passing = 0.1F, .disorder = 0.16F, .mottle = 0.06F, .relief = 0.1F, .clumping = 0.55F, .tuft = 4.0F, .run = 60.0F, .roundness = 0.45F};
PRESET material_fiber material_fiber_flax = {.diameter = 0.000018F, .roughness = 0.54F, .ior = 1.551F, .passing = 0.1F, .disorder = 0.08F, .mottle = 0.07F, .relief = 0.08F, .clumping = 0.6F, .tuft = 4.0F, .run = 140.0F, .roundness = 0.4F};
PRESET material_fiber material_fiber_jute = {.diameter = 0.000045F, .roughness = 0.5F, .ior = 1.55F, .passing = 0.06F, .disorder = 0.18F, .mottle = 0.16F, .relief = 0.1F, .clumping = 0.6F, .tuft = 4.0F, .run = 120.0F, .roundness = 0.35F};
PRESET material_fiber material_fiber_wool = {.diameter = 0.000025F, .roughness = 0.2F, .ior = 1.55F, .passing = 0.08F, .disorder = 0.32F, .mottle = 0.14F, .relief = 0.12F, .clumping = 0.5F, .tuft = 4.0F, .run = 40.0F, .roundness = 0.5F};
PRESET material_fiber material_fiber_silk = {
    .diameter = 0.0000121F,
    .roughness = 0.11F,
    .ior = 1.556F,
    .passing = 0.15F,
    .disorder = 0.015F,
    .mottle = 0.03F,
    .relief = 0.05F,
    .clumping = 0.4F, .tuft = 4.0F,
    .run = 400.0F,
    .roundness = 0.35F
};
PRESET material_fiber material_fiber_polyester = {
    .diameter = 0.0000125F,
    .roughness = 0.22F,
    .ior = 1.593F,
    .passing = 0.2F,
    .disorder = 0.03F,
    .mottle = 0.03F,
    .relief = 0.06F,
    .clumping = 0.4F, .tuft = 4.0F,
    .run = 300.0F,
    .roundness = 0.6F
};
PRESET material_fiber material_fiber_pile = {.diameter = 0.0000185F, .roughness = 0.14F, .ior = 1.593F, .disorder = 0.12F, .mottle = 0.08F, .relief = 0.12F, .clumping = 0.6F, .tuft = 4.0F, .run = 80.0F, .roundness = 0.8F};
PRESET material_fiber material_fiber_carbon = {.diameter = 0.000007F, .roughness = 0.2F, .ior = 2.3F, .disorder = 0.012F, .mottle = 0.03F, .relief = 0.05F, .clumping = 0.4F, .tuft = 4.0F, .run = 800.0F, .roundness = 0.4F};

PRESET material_hairs material_hairs_lint = {
    .strands = {.length = 0.005F, .length_spread = 1.2F, .width = 0.00002F, .width_spread = 0.5F, .depth = 0.00001F, .curvature_spread = 900.0F, .orientation_spread = 3.1416F, .density = 0.004F, .density_spread = 2.5F, .taper = 0.3F, .seed = 9U},
    .fiber = material_fiber_cotton,
    .color = {0.7F, 0.69F, 0.66F}, .paling = 0.8F,
    .curl = 700.0F,
    .lift = 0.0004F,
    .fuzz = 0.04F,
    .lie = 0.6F
};

PRESET material_hairs material_hairs_cotton = {
    .strands = {.length = 0.0016F, .length_spread = 1.2F, .width = 0.000018F, .width_spread = 0.5F, .depth = 0.000009F, .curvature_spread = 1800.0F, .orientation_spread = 3.1416F, .density = 0.012F, .density_spread = 2.5F, .taper = 0.3F, .seed = 9U},
    .fiber = material_fiber_cotton,
    .color = {0.6F, 0.6F, 0.58F}, .paling = 0.18F,
    .curl = 1100.0F,
    .lift = 0.0003F,
    .fuzz = 0.12F,
    .lie = 0.5F
};

PRESET material_hairs material_hairs_wool = {
    .strands = {.length = 0.0026F, .length_spread = 1.2F, .width = 0.000025F, .width_spread = 0.5F, .depth = 0.0000125F, .curvature_spread = 1500.0F, .orientation_spread = 3.1416F, .density = 0.05F, .density_spread = 2.5F, .taper = 0.3F, .seed = 9U},
    .fiber = material_fiber_wool,
    .color = {0.6F, 0.57F, 0.52F}, .paling = 0.15F,
    .curl = 900.0F,
    .lift = 0.0008F,
    .fuzz = 0.32F,
    .lie = 0.4F
};

PRESET material_hairs material_hairs_jute = {
    .strands = {.length = 0.0035F, .length_spread = 1.2F, .width = 0.000035F, .width_spread = 0.5F, .depth = 0.0000175F, .curvature_spread = 900.0F, .orientation_spread = 3.1416F, .density = 0.045F, .density_spread = 2.5F, .taper = 0.3F, .seed = 9U},
    .fiber = material_fiber_jute,
    .color = {0.68F, 0.54F, 0.35F}, .paling = 0.4F,
    .curl = 350.0F,
    .lift = 0.0006F,
    .fuzz = 0.12F,
    .lie = 0.5F
};
PRESET material_yarn material_yarn_jute = {.color = {0.43F, 0.29F, 0.15F}, .blend = {0.5F, 0.36F, 0.2F}, .blend_share = 0.35F, .fiber = material_fiber_jute, .diameter = 0.00098F, .reach = 0.02F, .drift = 5.3F, .shade = 0.05F, .wander = 0.06F, .twist = 150.0F, .unevenness = 0.07F, .slubs = 2.0F, .looseness = 0.35F, .slub_length = 0.012F, .slub_swell = 0.3F};
PRESET material_yarn material_yarn_linen = {.color = {0.25F, 0.4F, 0.68F}, .fiber = material_fiber_flax, .diameter = 0.00031F, .reach = 0.015F, .drift = 5.3F, .shade = 0.05F, .wander = 0.06F, .twist = 560.0F, .unevenness = 0.2F, .slubs = 5.0F, .looseness = 0.28F, .slub_length = 0.012F, .slub_swell = 0.8F};
PRESET material_yarn material_yarn_tweed = {.color = {0.62F, 0.59F, 0.52F}, .blend = {0.35F, 0.25F, 0.2F}, .blend_share = 0.06F, .fiber = material_fiber_wool, .diameter = 0.00082F, .plies = 2U, .ply_press = 0.35F, .ply_twist = -120.0F, .reach = 0.012F, .drift = 5.3F, .shade = 0.05F, .wander = 0.06F, .twist = 180.0F, .unevenness = 0.16F, .looseness = 0.6F};
PRESET material_yarn material_yarn_worsted = {.color = {0.3F, 0.012F, 0.015F}, .fiber = material_fiber_wool, .diameter = 0.00041F, .plies = 2U, .ply_press = 0.35F, .ply_twist = -300.0F, .reach = 0.012F, .drift = 5.3F, .shade = 0.05F, .wander = 0.06F, .twist = 440.0F, .unevenness = 0.1F, .looseness = 0.4F};
PRESET material_yarn material_yarn_cable_cotton = {.color = {0.7F, 0.66F, 0.57F}, .fiber = material_fiber_cotton, .diameter = 0.00042F, .plies = 2U, .ply_press = 0.35F, .ply_twist = -370.0F, .reach = 0.012F, .drift = 5.3F, .shade = 0.03F, .wander = 0.06F, .twist = 550.0F, .unevenness = 0.08F, .looseness = 0.22F};
PRESET material_yarn material_yarn_aran = {.color = {0.62F, 0.57F, 0.47F}, .fiber = material_fiber_wool, .diameter = 0.0021F, .plies = 4U, .ply_press = 0.35F, .ply_twist = -90.0F, .reach = 0.03F, .drift = 5.3F, .shade = 0.05F, .wander = 0.06F, .twist = 135.0F, .unevenness = 0.07F, .looseness = 0.3F};
