#pragma once

#include "../../shading/primitives.h"
#include "../stage.h"
#include "../structure/strands.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_yarn_plies = 8, material_sett_runs = 32, material_sett_dyes = 12 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_sett {
    uint8_t dyes PARAMETER(parameter_unit_one, 0, material_sett_dyes, "Dye of each run of yarns, 0 the yarn's own color")[material_sett_runs];
    uint16_t counts PARAMETER(parameter_unit_one, 0, 65535, "Yarns in each run")[material_sett_runs];
    uint32_t runs PARAMETER(parameter_unit_one, 0, material_sett_runs, "Runs in the order, 0 for one color");
    uint32_t mirrored PARAMETER(parameter_unit_one, 0, 1, "1 where the order turns back at its ends, as a tartan does");
} material_sett;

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
    float roundness PARAMETER(parameter_unit_one, 0.05F, 1.0F, "How round a fiber shows between its neighbors, pressed filament low, a fiber alone 1") USUAL(0.3F, 0.8F);
} material_fiber;

typedef struct material_yarn {
    packed_float3 color COLOR("Color of a mass of the fibers, linear Rec.709");
    packed_float3 blend COLOR("Color of a second fiber spun among them");
    float blend_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that second fiber");
    packed_float3 core COLOR("Color of the fibers dye never reached");
    float core_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a crest wear laid bare down to them");
    float dye_depth PARAMETER(parameter_unit_meter, 0.0F, 0.025F, "Depth of the dye ring, 0 where fiber color is uniform through its depth");
    float abrasion PARAMETER(parameter_unit_meter, 0.0F, 0.025F, "Depth worn from the exposed crest of a yarn") USUAL(0.0F, 0.0001F);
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
#include "../structure/relief.h"

struct Cloth_sample {
    float3 color;
    float3 normal;
    float3 power;
    float cover;
    float height;
    float passing;
    float ior;
    float open;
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
            .open = a.open + b.open,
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
            .open = a.open * weight,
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
        const float3 power = leaned + lobe * safe_div(packing, metal::max(even - drawn_out * tangent.z * tangent.z, packing * (lobe.x + lobe.y)));
        return {.color = color, .normal = normal, .power = power, .cover = 1.0F, .height = height, .passing = fiber.passing, .ior = fiber.ior, .open = 1.0F, .lead = 1.0F, .element = element};
    }

    auto warped(const metal::float2x2 deformation, const float2 grade = float2(0.0F)) const -> Cloth_sample {
        const metal::float2x2 across = metal::transpose(deformation);
        const float2 flat = across * normal.xy;
        const float2 lift = grade * normal.z;
        const float3 facing(flat - lift, normal.z);
        const float scaled = safe_div(1.0F, metal::length(facing));
        const metal::float2x2 energy(power.x, power.z, power.z, power.y);
        const metal::float2x2 next = across * energy * deformation + Dual<2>::outer(lift, lift) - Dual<2>::outer(flat, lift) - Dual<2>::outer(lift, flat);
        return with<&Cloth_sample::normal, &Cloth_sample::power>(*this, facing * scaled, float3(next[0].x, next[1].y, next[0].y) * (scaled * scaled));
    }

    auto resolved() const -> Cloth_sample { return *this * (1.0F / metal::max(cover, FLT_MIN)); }

    auto slope() const -> float2 { return safe_div(-normal.xy, float2(normal.z)); }

    auto lit(const metal_surface_properties beneath) const -> metal_surface_properties {
        const Cloth_sample mean = resolved();
        const float2 lean = mean.slope();
        const float upright = safe_div(1.0F, mean.normal.z);
        const float3 hidden = mean.power * upright * upright - float3(lean * lean, lean.x * lean.y);
        const float rounding = float(CHAR_BIT) * FLT_EPSILON * (metal::length_squared(lean) + 1.0F);
        const float total = metal::max(hidden.x + hidden.y, 0.0F);
        const float2 spread = safe_div(float2(hidden.x - hidden.y, 2.0F * hidden.z), float2(total));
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
            total > rounding ? spread / metal::max(metal::length(spread), 1.0F) : float2(0.0F),
            cover > 0.0F ? mean.ior : beneath.ior,
            metal::saturate(cover),
            float(mean.passing > 0.0F),
            float4(body, mean.passing));
    }

    auto over(const Surface_state held, const float depth, const metal_surface_properties surface) const -> Surface_state {
        const Dual<2> rise(cover > 0.0F ? height / cover : -depth, held.stock.differential(float3(slope(), 0.0F)));
        const float visible = held.local_visibility * metal::saturate(safe_div(open, cover, 1.0F));
        return held.raised(rise).with<&Surface_state::surface, &Surface_state::element, &Surface_state::local_visibility>(surface, element, visible);
    }

    auto over(const Surface_state held, const float depth) const -> Surface_state { return over(held, depth, lit(held.surface)); }

    auto bedded(const Surface_state ground) const -> Surface_state;
};

struct Crossed_sample {
    Cloth_sample first;
    Cloth_sample second;

    friend auto operator+(const Crossed_sample a, const Crossed_sample b) -> Crossed_sample { return {a.first + b.first, a.second + b.second}; }

    friend auto operator*(const Crossed_sample a, const float weight) -> Crossed_sample { return {a.first * weight, a.second * weight}; }

    auto over(const Surface_state held, const float depth) const -> Surface_state {
        const Cloth_sample whole = first + second;
        const auto optics = whole.lit(held.surface);
        const auto crossed = [&] {
            const auto one = [&](const Cloth_sample system) { return with<&metal_surface_properties::opacity>(system.lit(held.surface), 1.0F); };
            return with<&metal_surface_properties::opacity, &metal_surface_properties::roughness, &metal_surface_properties::anisotropy>(
                phase_mixed(one(first), one(second), second.cover / whole.cover), optics.opacity, optics.roughness, optics.anisotropy);
        };
        return whole.over(held, depth, metal::min(first.cover, second.cover) > 0.0F ? crossed() : optics);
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

    static auto along(const material_yarn yarn, const uint key, const float length) -> Yarn_irregularity {
        const float phase = length / yarn.reach;
        const Yarn_irregularity near = drawn(key, phase);
        const Yarn_irregularity far = drawn(pcg(uint3(key, 1U, 0U)).x, phase / yarn.drift);
        return {M_SQRT1_2_F * (near.value + far.value), (M_SQRT1_2_F / yarn.reach) * (near.slope + far.slope / yarn.drift)};
    }

    auto displacement(const material_yarn yarn, const float pitch) const -> float2 {
        const float2 shift = yarn.wander * yarn.diameter * float2(value.y, slope.y);
        const float free = safe_div(2.0F * shift.x, pitch);
        const float restraint = metal::rsqrt(1.0F + free * free);
        return shift * float2(restraint, restraint * restraint * restraint);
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
    float2 lay = float2(1.0F, 0.0F);
    float cut = 0.0F;
    float pitch = 0.0F;
    float bank = 0.0F;
    float drift = 0.0F;

    auto end_face() const -> float { return cut * metal::abs(lay.y); }

    auto projected_run(const material_fiber fiber) const -> float {
        const float span = metal::min(fiber.tuft, fiber.run);
        return cut > 0.0F ? metal::sqrt(metal::mix(fiber.run * fiber.run, span * span, cut * lay.y * lay.y)) : fiber.run;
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
    float2 rise;
    float fiber;

    auto above(const Yarn_section other) const -> float {
        const float spread = 0.5F * metal::length(float4(rise - other.rise, M_SQRT1_2_F * float2(fiber, other.fiber)));
        return metal::smoothstep(-spread, spread, height - other.height);
    }
};

struct Fiber_bundle {
    float rise;
    float2 slope;
    float tone;
    float rank;
};

struct Fiber_course {
    float rise;
    float2 slope;
    float tone;
    float dye;
    float3 power;
    float drift;
    float variance;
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

// --- [COMPOSITING]

static inline auto laid_in(const Surface_state ground, const Surface_state fibers) -> Surface_state {
    const float share = fibers.surface.opacity;
    const auto surface =
        with<&metal_surface_properties::opacity>(phase_mixed(ground.surface, with<&metal_surface_properties::opacity>(fibers.surface, 1.0F), share), metal::mix(ground.surface.opacity, 1.0F, share));
    return fibers.with<&Surface_state::surface, &Surface_state::height, &Surface_state::coat, &Surface_state::element, &Surface_state::local_visibility>(surface,
        mix(ground.height, fibers.height, share),
        mix(ground.coat, fibers.coat, share),
        share > 0.5F ? fibers.element : ground.element,
        metal::mix(ground.local_visibility, fibers.local_visibility, share));
}

inline auto Cloth_sample::bedded(const Surface_state ground) const -> Surface_state { return laid_in(ground, over(ground, 0.0F)); }

// --- [SETTS]

static inline auto sett_yarns(const material_sett sett) -> uint {
    return fold(Steps<material_sett_runs>(sett.runs), 0U, [&](const uint run, const uint sum) { return sum + sett.counts[run]; }) * (sett.mirrored != 0U ? 2U : 1U);
}

static inline auto sett_mean(const material_sett sett, const float3 own, const packed_float3* const palette, const float2 ends) -> float3 {
    const auto ordered = [&](const float period) {
        const float2 turns = metal::floor(ends / period);
        const float2 inside = ends - period * turns;
        const float sides = sett.mirrored != 0U ? 2.0F : 1.0F;
        const auto summed = [&](const uint run, const float4 held) {
            const float count = float(sett.counts[run]);
            const auto reached = [&](const float start) { return metal::clamp(inside - start, 0.0F, count); };
            const float2 part = reached(held.w) + (sides - 1.0F) * reached(period - held.w - count);
            const uint dye = metal::min(uint(sett.dyes[run]), uint(material_sett_dyes));
            return float4(held.rgb + (sides * count * (turns.y - turns.x) + part.y - part.x) * (dye == 0U ? own : float3(palette[dye - 1U])), held.w + count);
        };
        return fold(Steps<material_sett_runs>(sett.runs), float4(0.0F), summed).rgb / (ends.y - ends.x);
    };
    const uint yarns = sett_yarns(sett);
    return yarns > 0U ? ordered(float(yarns)) : own;
}

// --- [REPEATS]

static inline auto yarn_repeat(const uint first, const uint second) -> uint {
    const uint2 common = fold(Steps<32U>(), uint2(first, second), [](const uint, const uint2 held) { return uint2(held.y, held.x % held.y); }, [](const uint2 held) { return held.y > 0U; });
    const ulong common_period = ulong(first / common.x) * second;
    return second > 0U && common_period <= ulong(1U << 24U) ? uint(common_period) : first;
}

// --- [YARN_SECTIONS]

static inline auto fiber_edge_radius(const float width) -> float { return metal::sqrt(1.0F - 8.0F / 9.0F * metal::saturate(width)); }

static inline auto yarn_slub(const material_yarn yarn, const uint key, const float along) -> float3 {
    const float cell = metal::max(safe_div(1.0F, yarn.slubs), yarn.slub_length);
    const float place = safe_div(along, cell);
    const float first = metal::floor(place) - 1.0F;
    return fold(Steps<3U>(yarn.slubs * yarn.slub_length > 0.0F ? 3U : 0U), float3(0.0F), [&](const uint index, const float3 held) {
        const float site = first + float(index);
        const float4 draw = unit_draws(pcg(uint4(key, as_type<uint>(int(site)), 0U, 2U)));
        const float reach = 0.5F * yarn.slub_length * (0.5F + draw.z);
        const float t = metal::clamp((place - site - draw.x) * cell / reach, -1.0F, 1.0F);
        const float s = 1.0F - t * t;
        return held + float3(2.0F * draw.w * yarn.slub_swell * float2(s * s, -4.0F * t * s / reach), s);
    });
}

static inline auto ply_radius(const material_yarn yarn) -> float {
    const float girth = (1.0F + yarn.ply_press) * metal::sin(M_PI_F / float(metal::max(yarn.plies, 2U)));
    return yarn.plies > 1U ? girth / (1.0F + girth) : 1.0F;
}

static inline auto yarn_section(const material_yarn yarn, const Yarn_path path, const metal::float2x2 footprint) -> Yarn_section {
    const Yarn_irregularity changes = Yarn_irregularity::along(yarn, path.key, path.along);
    const float4 wander = changes.value;
    const float3 slub = yarn_slub(yarn, path.key, path.along);
    const float thickness = lognormal(yarn.unevenness, wander.x) * (1.0F + slub.x);
    const float radius = path.radius * thickness * metal::rsqrt(path.flatness);
    const float2 displacement = changes.displacement(yarn, path.pitch);
    const float wandering = path.drift + displacement.y;
    const float2 offset = path.offset - float2(0.0F, displacement.x);
    const float reached = metal::length(offset);
    const float2 outward = reached > 0.0F ? offset / reached : float2(0.0F, 1.0F);
    const metal::float2x2 frame = rotation(path.heading);
    const float2 edge = frame * float2(outward.x - wandering * outward.y, outward.y);
    const float pixel = metal::length(edge * footprint);
    const float fringe = metal::max3(yarn.looseness * radius, pixel, 0.5F * yarn.fiber.diameter);

    const auto spun = [&]() -> Yarn_section {
        const float grade = yarn.unevenness * changes.slope.x + slub.y / (1.0F + slub.x);
        const float end_face = path.end_face();
        const float squash = path.flatness * metal::rsqrt(thickness) * (1.0F - end_face);
        const float2 inside = offset * metal::min(1.0F / radius, fiber_edge_radius(fringe / radius) / metal::max(reached, FLT_MIN));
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
        const float shoulder = metal::min(0.5F * fringe / radius, ply);
        const float chord = metal::sqrt(metal::max(ply * ply - lobe.y * lobe.y, shoulder * shoulder));
        const float opening = 1.0F + lobe.x / chord;
        const float outline = metal::mix(lobe.x + chord, 1.0F, yarn.looseness);
        const float groove = (yarn.looseness - 1.0F) * lobe.y * opening;

        const float girth = 0.5F * yarn.diameter * metal::rsqrt(path.flatness) * ply;
        const float leaning = math_tau * yarn.twist * girth;
        const float lay = metal::rsqrt(1.0F + leaning * leaning);
        const float elevation = (radius - metal::dot(inside, offset)) / dome;
        const float swelling = radius * (grade + path.widening) / dome - 0.5F * grade * elevation;
        const float across = squash * (groove - inside.y * outline / dome);
        const float climb = outline * (swelling - inside.x / dome) - math_tau * yarn.ply_twist * radius * facing * groove;
        const float2 slope(path.climb + squash * climb - wandering * across, path.bank + across);
        const float arc = metal::asin(metal::clamp(lobe.y / ply, -1.0F, 1.0F)) + turn + opening * (offset.y / radius - inside.y) / facing;
        const float azimuth = metal::mix(arc, offset.y / radius, end_face);
        const float rate = metal::mix(opening / (radius * facing), 1.0F / radius, end_face);
        const float twist = math_tau * (yarn.twist + (1.0F - end_face) * opening * yarn.ply_twist);
        const float2 transfer(-twist - rate * (wandering + offset.y * (grade + path.widening)), rate);
        const float2 place(girth * lay * (azimuth - math_tau * yarn.twist * path.along), path.along / lay);
        const metal::float2x2 rates(girth * lay * transfer, float2(1.0F / lay, 0.0F));
        const float2 direction(1.0F, -transfer.x / transfer.y);
        const float3 tangent = metal::normalize(float3(direction, metal::dot(direction, slope)));
        const uint key = pcg(uint3(path.key, as_type<uint>(int(strand - plies * metal::floor(strand / plies))), 3U)).x;

        const float ramp_deviation = metal::rsqrt(20.0F);
        const float2 tuft = yarn.fiber.diameter * float2(yarn.fiber.tuft, path.projected_run(yarn.fiber));
        const float parted = yarn.fiber.clumping * noise_visibility(pixel / tuft.x) * float(yarn.looseness > 0.0F);
        const auto strayed = [&] {
            const metal::float2x2 area = Dual<2>::diagonal(1.0F / tuft) * metal::transpose(rates) * metal::transpose(frame) * footprint;
            return ramp_deviation / noise_deviation * gradient_noise(key)(place / tuft, area).value;
        };
        const float stray = parted > 0.0F ? parted * strayed() : 0.0F;
        return {
            path,
            wander,
            path.lift + squash * elevation * outline,
            slope,
            metal::smoothstep(0.0F, 1.0F, 0.5F + ((radius * outline - reached) / fringe + stray) * metal::rsqrt(1.0F - parted * parted)),
            place,
            rates,
            safe_normalize(metal::mix(tangent, float3(path.lay.x * direction, path.lay.y), path.cut)),
            facing,
            key,
            metal::saturate(slub.z),
            (frame * slope) * footprint,
            yarn.fiber.diameter
        };
    };
    return radius > 0.0F && reached < radius + fringe ? spun() : Yarn_section{};
}

// --- [YARN_CRESTS]

template <uint Count, typename Curve>
static inline auto sample_yarn_crest(const Curve curve, const float2 point, const float2 range, const float length, const float flatness, const uint key) -> Yarn_path {
    constexpr float outside = 64.0F;
    const auto risen = [&](const float t) {
        const float4 at = curve(metal::clamp(t, range.x, range.y));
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
    const float3 way = curve(metal::min(t + 0.125F * step, range.y)).xyz - curve(metal::max(t - 0.125F * step, range.x)).xyz;
    const float across = metal::length(way.xy);
    const float2 heading = across > 0.0F ? way.xy / across : float2(1.0F, 0.0F);
    const float2 lay = safe_normalize(float2(across, way.z));
    return {.along = length * t, .offset = (point - center.xy) * rotation(heading), .heading = heading, .lift = center.z, .flatness = flatness, .radius = center.w, .key = key, .lay = lay};
}

// --- [FIBERS]

static inline auto sample_resolved_fibers(const material_fiber fiber, const Yarn_section section, const float width) -> Fiber_bundle {
    const float length = fiber.run * fiber.diameter;
    const float bend = fiber.disorder / Yarn_irregularity::steepness;
    return fold(Steps<2U>(), Fiber_bundle{}, [&](const uint layer, const Fiber_bundle held) {
        const Yarn_irregularity sway = Yarn_irregularity::drawn(section.key + layer, section.place.y / length);
        const float side = 1.0F - 2.0F * float(layer);
        const float place = (section.place.x + side * fiber.disorder * section.place.y) / fiber.diameter + bend * fiber.run * sway.value.x;
        const float whole = metal::floor(place);
        const float t = (2.0F * (place - whole) - 1.0F) * fiber_edge_radius(metal::max(2.0F * width, FLT_EPSILON));
        const float4 draw = unit_draws(pcg(uint4(section.key, as_type<uint>(int(whole)), layer, 5U)));
        const float dome = metal::sqrt(1.0F - t * t);
        const float rise = fiber.diameter * (0.5F * fiber.roundness * dome + draw.x);
        return rise > held.rise ? Fiber_bundle{rise, -fiber.roundness * t / dome * (section.rates[0] + (side * fiber.disorder + bend * sway.slope.x) * section.rates[1]), 2.0F * draw.y - 1.0F, draw.z}
                                : held;
    });
}

static inline auto sample_fiber_bundles(const material_fiber fiber, const Yarn_section section, const metal::float2x2 footprint) -> Fiber_course {
    constexpr uint neighbors = 7U;
    const metal::float2x2 frame = rotation(section.path.heading);
    const float pitch = fiber.diameter * fiber.tuft;
    const float run = fiber.diameter * fiber.run;
    const float bend = metal::min(0.5F, fiber.disorder * run / (pitch * Yarn_irregularity::steepness));
    const float2 place = section.place / float2(pitch, run);
    const float first = metal::floor(place.x) - float(neighbors / 2U);
    const float height = fiber.relief * pitch;
    const float end_face = section.path.end_face();
    const float2 cohesion = metal::sqrt(float2(1.0F - end_face, end_face));
    return fold(Steps<neighbors>(), Fiber_course{}, [&](const uint index, const Fiber_course held) {
        const float number = first + float(index);
        const uint4 key = pcg(uint4(section.key, as_type<uint>(int(number)), 0U, 6U));
        const float4 draw = unit_draws(key);
        const Yarn_irregularity curl = Yarn_irregularity::drawn(key.y, place.y + draw.z);
        const float spread = 0.5F * fiber.clumping * metal::rsqrt(fiber.tuft);
        const float width = 0.5F + 0.5F * draw.x + 0.5F * spread * curl.value.z;
        const float center = number + 0.5F + 0.5F * (draw.y - 0.5F) + bend * curl.value.x;
        const float offset = (place.x - center) / width;
        const float drift = bend * pitch * curl.slope.x / run;
        const float taper = 0.5F * spread * offset * pitch * curl.slope.z / run;
        const float2 rate = (section.rates[0] - (drift + taper) * section.rates[1]) / (pitch * width);
        const float2 gradient = frame * rate;
        const float2 across = gradient * footprint;
        const auto traced = [&]() -> Fiber_course {
            const auto profile = Profile<Crease_profile>{Crease_profile{1.0F}}.averaged(offset, Blur::of(across, 0.0F));
            const float shade = M_SQRT1_2_F * (metal::sqrt(3.0F) * (2.0F * draw.w - 1.0F) + curl.value.y);
            const float dye = metal::dot(cohesion, float2(normal_quantile(unit_draws(pcg(key)).x), curl.value.w));
            const float2 slope = height * profile.rate * rate;
            const float3 power = height * height * profile.slope_variance * float3(gradient * gradient, gradient.x * gradient.y);
            return {
                held.rise + height * profile.level,
                held.slope + slope,
                held.tone + profile.level * shade,
                held.dye + profile.level * dye,
                held.power + power,
                held.drift + profile.level * drift,
                held.variance + profile.level * profile.level
            };
        };
        return metal::abs(offset) < 1.0F + 1.5F * metal::length(across) ? traced() : held;
    });
}

// --- [YARN_APPEARANCE]

static inline auto shade_yarn_section(const material_yarn yarn, const Yarn_section section, const float3 dyed, const metal::float2x2 footprint) -> Cloth_sample {
    constexpr uint most = 4U;
    constexpr float growth = 4.0F;
    const material_fiber fiber = with<&material_fiber::run>(yarn.fiber, section.path.projected_run(yarn.fiber));
    const metal::float2x2 frame = rotation(section.path.heading);
    const metal::float2x2 local = metal::transpose(frame) * footprint;
    const float2 across = section.rates[0] * local / fiber.diameter;
    const float2 along = section.rates[1] * local / fiber.diameter;
    const float squeezed = metal::length(across);
    const float finest = noise_visibility(squeezed);
    const Fiber_bundle fine = finest > 0.0F ? sample_resolved_fibers(fiber, section, squeezed) : Fiber_bundle{};
    const float span = metal::max(squeezed / fiber.tuft, metal::length(along) / fiber.run);
    const float held_together = 1.0F - metal::powr(1.0F - fiber.clumping, fiber.tuft);
    const float distinct = held_together * noise_visibility(span / 1.5F);
    const Fiber_course courses = distinct > 0.0F ? sample_fiber_bundles(fiber, section, footprint) : Fiber_course{};

    const float octaves = metal::clamp(metal::ceil(metal::log2(2.0F * section.path.radius / fiber.diameter) / metal::log2(growth)), 1.0F, float(most));
    const float share = 1.0F / (octaves * noise_deviation * noise_deviation);
    const Fiber_bundle broad = fold(Steps<most>(octaves), Fiber_bundle{}, [&](const uint octave, const Fiber_bundle held) {
        const float wide = metal::powr(growth, float(octave + 1U));
        const auto drawn = [&]() -> Fiber_bundle {
            const float lean = fiber.disorder * (1.0F - 2.0F * float(octave & 1U));
            const Dual<2> noise = gradient_noise(section.key + octave)(float2(section.place.x + lean * section.place.y, section.place.y / fiber.run) / (wide * fiber.diameter),
                metal::transpose(metal::float2x2((across + lean * along) / wide, along / (fiber.run * wide))));
            return {
                held.rise + fiber.relief * wide * fiber.diameter * noise.value,
                held.slope + fiber.relief * (noise.slope.x * (section.rates[0] + lean * section.rates[1]) + noise.slope.y / fiber.run * section.rates[1]),
                held.tone + metal::sqrt(share) * noise.value,
                held.rank + 1.0F / octaves - share * noise.variance
            };
        };
        return squeezed < 2.0F * wide ? drawn() : held;
    });
    const float diffuse = 1.0F - distinct;
    const float dye = metal::mix(broad.tone, courses.dye, distinct);
    const Fiber_bundle bundles{
        metal::mix(broad.rise, courses.rise, distinct),
        metal::mix(broad.slope, courses.slope, distinct),
        metal::mix(broad.tone, courses.tone, distinct),
        diffuse * diffuse * broad.rank + distinct * distinct * courses.variance
    };

    const auto gathered = [&](const float amount) {
        const auto among = [&] {
            return normal_survival((normal_quantile(1.0F - metal::min(amount, 1.0F)) - fiber.clumping * dye) * metal::rsqrt(1.0F - fiber.clumping * fiber.clumping * metal::saturate(bundles.rank)));
        };
        const float parts = amount > 0.0F ? among() : 0.0F;
        return metal::mix(parts, float(fine.rank < parts), finest);
    };
    const float crest = section.path.crest * section.facing * section.facing;
    const float rubbed_depth = yarn.abrasion * crest;
    const float exposed = yarn.dye_depth > 0.0F ? metal::smoothstep(yarn.dye_depth, yarn.dye_depth + fiber.diameter, rubbed_depth) : 0.0F;
    const float rubbed = metal::mix(yarn.core_share * crest, 1.0F, exposed);
    const float3 spun = metal::mix(metal::mix(dyed, float3(yarn.blend), gathered(yarn.blend_share)), float3(yarn.slub_color), gathered(yarn.slub_share * section.slub));
    const float3 mixed = metal::mix(spun, float3(yarn.core), gathered(rubbed));
    const float variances = metal::saturate(bundles.rank) + finest * finest / 3.0F;
    const float tone = yarn.shade * (section.wander.z - 0.5F * yarn.shade) + fiber.mottle * (bundles.tone + finest * fine.tone - 0.5F * fiber.mottle * variances);
    const float3 color = mixed * metal::exp(tone);

    const float2 slope = section.slope + bundles.slope + finest * fine.slope;
    const float3 normal = metal::normalize(float3(-(frame * slope), 1.0F));
    const float turning = distinct * courses.drift * section.rates[1].x / section.rates[0].y;
    const float2 swept = section.tangent.xy + float2(0.0F, turning * section.tangent.x);
    const float3 tangent = safe_normalize(float3(frame * swept, section.tangent.z + metal::dot(slope, swept) - metal::dot(section.slope, section.tangent.xy)));
    const float packing = 0.5F * fiber.roundness * fiber.roundness * metal::max(1.0F - finest, fiber.roughness * fiber.roughness);
    const float worn = metal::min(rubbed_depth, 0.5F * section.path.radius);
    const Cloth_sample lit = Cloth_sample::lying(fiber, color, tangent, normal, section.height + bundles.rise + finest * fine.rise - worn, packing, section.path.key);
    const float strength = normal.z * distinct;
    return with<&Cloth_sample::power>(lit, lit.power + strength * strength * courses.power);
}

static inline auto average_yarn_appearance(const material_yarn yarn, const float3 dyed, const float2 heading, const float climb, const float compression) -> Cloth_sample {
    constexpr float crowned = 2.0F / 3.0F;
    const float2 aside(-heading.y, heading.x);
    const float lay = 0.25F * M_PI_F * M_PI_F * yarn.diameter * (yarn.ply_twist + yarn.twist * ply_radius(yarn));
    const float flatness = 1.0F - compression;
    const float edge = metal::min(fiber_edge_radius(metal::max(yarn.looseness, yarn.fiber.diameter * metal::sqrt(flatness) / yarn.diameter)), 1.0F - 0x1p-16F);
    const float rounded = flatness * flatness * (0.5F * metal::log((1.0F + edge) / (1.0F - edge)) - edge + edge * edge / (1.0F + edge));
    const float thick = crowned * metal::saturate(yarn.slubs * yarn.slub_length) * yarn.slub_share;
    const float3 spun = metal::mix(metal::mix(dyed, float3(yarn.blend), yarn.blend_share), float3(yarn.slub_color), thick);
    const float worn = yarn.dye_depth > 0.0F ? metal::smoothstep(yarn.dye_depth, yarn.dye_depth + yarn.fiber.diameter, yarn.abrasion * crowned) : 0.0F;
    const float3 color = metal::mix(spun, float3(yarn.core), metal::mix(crowned * metal::saturate(yarn.core_share), 1.0F, worn));
    const Cloth_sample level =
        Cloth_sample::lying(yarn.fiber, color, metal::normalize(float3(heading + lay * aside, 0.0F)), float3(0.0F, 0.0F, 1.0F), 0.0F, 0.5F * yarn.fiber.roundness * yarn.fiber.roundness, 0U);
    return with<&Cloth_sample::power>(level, level.power + float3(rounded * aside * aside + climb * climb * heading * heading, rounded * aside.x * aside.y + climb * climb * heading.x * heading.y));
}

// --- [YARN_VISIBILITY]

static inline auto fiber_horizon(const float gap, const float aperture) -> float { return safe_div(gap * gap, aperture * aperture + gap * gap); }

template <size_t Count, typename Shade>
static inline auto composite_yarn_sections(const metal::array<Yarn_section, Count> sections, const Shade shade) -> decltype(shade(0U)) {
    struct Stack {
        decltype(shade(0U)) sample;
        float weight;
        float cover;
    };

    const Stack visible = fold(Steps<uint(Count)>(), Stack{}, [&](const uint index, const Stack sum) {
        const float light = fold(Steps<uint(Count)>(), sections[index].cover, [&](const uint other, const float held) {
            return other != index && sections[other].cover * held > 0.0F ? held * (1.0F - sections[other].cover * sections[other].above(sections[index])) : held;
        });
        return Stack{light > 0.0F ? sum.sample + shade(index) * light : sum.sample, sum.weight + light, sum.cover + (1.0F - sum.cover) * sections[index].cover};
    });
    return visible.sample * safe_div(visible.cover, visible.weight);
}

// --- [FILTERING]

template <uint Finest, typename Near, typename Far>
static inline auto sample_filtered_cloth(const Surface_location at, const float feature, const Near near, const Far far, const float unresolved = 0.0F, const float aperture = 0.0F)
    -> decltype(far(0.0F)) {
    constexpr float resolved = 0.4F;
    const float width = at.footprint();
    const float2 lengths(metal::length(at.dx), metal::length(at.dy));
    const float2 wanted = lengths / metal::max(resolved * feature, FLT_MIN);
    const float2 samples = metal::max(wanted, safe_div(2.0F * lengths, float2(aperture)));
    const uint2 sides = uint2(metal::clamp(metal::ceil(samples), 1.0F, float(Finest)));
    const uint count = sides.x * sides.y;
    const float filtered = feature > 0.0F ? metal::smoothstep(0.7F, 1.0F, metal::max(wanted.x, wanted.y) / float(Finest)) : 1.0F;
    const float distance = metal::mix(filtered, 1.0F, unresolved);
    const auto close = [&] {
        const metal::float2x2 footprint(at.dx.xy / float(sides.x), at.dy.xy / float(sides.y));
        return fold(Steps<Finest * Finest>(count), decltype(far(0.0F)){}, [&](const uint tap, const decltype(far(0.0F)) sum) {
            const float2 shift = (float2(tap % sides.x, tap / sides.x) + 0.5F) / float2(sides) - 0.5F;
            return sum + near(at.point.xy + at.dx.xy * shift.x + at.dy.xy * shift.y, footprint);
        }) * ((1.0F - distance) / float(count));
    };
    const auto seen = distance < 1.0F ? close() : decltype(far(0.0F)){};
    return distance > 0.0F ? seen + far(width) * distance : seen;
}

// --- [LOOSE_FIBERS]

inline auto material_hairs::operator()(const Surface_state held) const -> Surface_state {
    const auto loose = [&] {
        const material_strands curled = with<&material_strands::curvature_spread>(strands, metal::length(float2(curl, strands.curvature_spread)));
        const Strand_sample sample = curled.drawn<material_strand_furred>(straight_guide(held.stock, 0.0F));
        const float cover = metal::saturate(sample.coverage());
        const float2 tangent = sample.direction(held.stock);
        const Dual<2> arch = sample.order > 0.0F ? squared(1.0F - squared(sample.run())) : Dual<2>(8.0F / 15.0F);
        const Dual<2> rise = arch * (lift * (1.0F - lie) * cover);
        const float2 grade = metric_relief(held.stock, rise).slope;
        const float3 facing = metal::normalize(float3(-grade, 1.0F));
        const float3 heading = safe_normalize(float3(tangent, metal::dot(tangent, grade)));
        const Cloth_sample laid = Cloth_sample::lying(fiber, metal::mix(held.surface.base.rgb, float3(color), paling), heading, facing, 0.0F, 0.5F * fiber.roundness * fiber.roundness, 0U);
        const auto surface = with<&metal_surface_properties::opacity>(phase_mixed(held.surface, laid.lit(held.surface), cover), metal::mix(held.surface.opacity, 1.0F, cover));
        const float visibility = 1.0F - cover * fiber_horizon(rise.value, strands.length);
        return held.raised(sample.height + rise).with<&Surface_state::surface, &Surface_state::local_visibility>(roughened(surface, sample.spread, held.stock), held.local_visibility * visibility);
    };
    const Surface_state covered = strands.density * strands.length * strands.width > 0.0F ? loose() : held;
    const auto fine = [&] {
        const float inherited = (1.0F - fuzz) * covered.surface.fuzz.a;
        const float share = fuzz / (inherited + fuzz);
        const float3 tint = metal::mix(covered.surface.fuzz.rgb, metal::mix(held.surface.base.rgb, float3(color), paling), share);
        const float roughness = metal::mix(covered.surface.fuzz_roughness, lie, share);
        return covered.with<&Surface_state::surface>(with<&metal_surface_properties::fuzz, &metal_surface_properties::fuzz_roughness>(covered.surface, float4(tint, inherited + fuzz), roughness));
    };
    return fuzz > 0.0F ? fine() : covered;
}

#endif
