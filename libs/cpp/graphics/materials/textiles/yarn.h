#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/primitives.h"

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
#ifdef __METAL_VERSION__
    auto operator()(const Dual<2> across, const Dual<2> along, const Dual<2> breadth, const uint element) const -> Strand_texture;
#endif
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
#ifdef __METAL_VERSION__
    template <uint Candidates = material_strand_tooled>
    auto brushed(const Surface_state held, const Dual<2> opacity) const -> struct Cloth_layer;
#endif
    STAGE
} material_hairs;

#ifdef __METAL_VERSION__

#include "graphics/materials/structure/relief.h"
#include "graphics/shading/fields/gradient_noise.h"
#include "graphics/shading/surfaces/microflake.h"

struct Cloth_layer {
    Surface_state state;
    Dual<2> opacity;
};

struct Cloth_sample {
    float3 color;
    float3 normal;
    float3 power;
    float cover;
    float height;
    float2 edge;
    float2 grade;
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
            .edge = a.edge + b.edge,
            .grade = a.grade + b.grade,
            .passing = a.passing + b.passing,
            .ior = a.ior + b.ior,
            .open = a.open + b.open,
            .lead = metal::max(a.lead, b.lead),
            .element = b.lead > a.lead ? b.element : a.element
        };
    }

    friend auto operator*(const Cloth_sample a, const Dual<2> share) -> Cloth_sample {
        const float weight = share.value;
        return {
            .color = a.color * weight,
            .normal = a.normal * weight,
            .power = a.power * weight,
            .cover = a.cover * weight,
            .height = a.height * weight,
            .edge = a.edge * weight + a.cover * share.slope,
            .grade = a.grade * weight + a.height * share.slope,
            .passing = a.passing * weight,
            .ior = a.ior * weight,
            .open = a.open * weight,
            .lead = a.lead * weight,
            .element = a.element
        };
    }

    static auto lying(const material_fiber fiber, const float3 color, const float3 tangent, const float3 normal, const Dual<2> height, const float packing, const uint element) -> Cloth_sample {
        const float loose = metal::min(fiber.disorder * fiber.disorder, 1.0F);
        const float alpha = metal::clamp(fiber.roughness * fiber.roughness, shading::slimmest_fiber * shading::slimmest_fiber, 1.0F);
        const float slender = 1.0F - alpha * alpha;
        const float even = 1.0F - slender * loose / 3.0F;
        const float drawn_out = slender * (1.0F - loose);
        const float2 along = normal.z * tangent.xy - tangent.z * normal.xy;
        const float3 leaned(normal.xy * normal.xy, normal.x * normal.y);
        const float3 lobe = even * (leaned + normal.z * normal.z * float3(1.0F, 1.0F, 0.0F)) - drawn_out * float3(along * along, along.x * along.y);
        const auto lost = height.slope_covariance * (normal.z * normal.z);
        const float3 power = leaned + float3(lost[0].x, lost[1].y, lost[0].y) + lobe * safe_div(packing, metal::max(even - drawn_out * tangent.z * tangent.z, packing * (lobe.x + lobe.y)));
        return {
            .color = color,
            .normal = normal,
            .power = power,
            .cover = 1.0F,
            .height = height.value,
            .edge = 0.0F,
            .grade = height.slope,
            .passing = fiber.passing,
            .ior = fiber.ior,
            .open = 1.0F,
            .lead = 1.0F,
            .element = element
        };
    }

    auto warped(const metal::float2x2 deformation, const float2 climb = float2(0.0F)) const -> Cloth_sample {
        const metal::float2x2 across = metal::transpose(deformation);
        const float2 flat = across * normal.xy;
        const float2 lift = climb * normal.z;
        const float3 facing(flat - lift, normal.z);
        const float scaled = safe_div(1.0F, metal::length(facing));
        const metal::float2x2 energy(power.x, power.z, power.z, power.y);
        const metal::float2x2 next = across * energy * deformation + Dual<2>::outer(lift, lift) - Dual<2>::outer(flat, lift) - Dual<2>::outer(lift, flat);
        return with<&Cloth_sample::normal, &Cloth_sample::power, &Cloth_sample::edge, &Cloth_sample::grade>(
            *this, facing * scaled, float3(next[0].x, next[1].y, next[0].y) * (scaled * scaled), across * edge, across * grade + cover * climb);
    }

    auto area() const -> Dual<2> { return {cover, edge}; }

    auto resolved() const -> Cloth_sample {
        const float inverse = safe_div(1.0F, cover);
        const Cloth_sample mean = *this * inverse;
        return with<&Cloth_sample::edge, &Cloth_sample::grade>(mean, float2(0.0F), (grade - mean.height * edge) * inverse);
    }

    auto lit(const metal_surface_properties beneath) const -> metal_surface_properties {
        const Cloth_sample mean = resolved();
        const float2 lean = safe_div(-mean.normal.xy, float2(mean.normal.z));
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
        const Cloth_sample layer = cover > 1.0F ? resolved() : *this;
        const Dual<2> rise(layer.height - depth * (1.0F - layer.cover), held.stock.differential(float3(layer.grade + depth * layer.edge, 0.0F)));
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

    friend auto operator*(const Crossed_sample a, const Dual<2> weight) -> Crossed_sample { return {a.first * weight, a.second * weight}; }

    auto over(const Surface_state held, const float depth, const bool supported) const -> Surface_state {
        const Cloth_sample whole = first + second;
        const auto optics = whole.lit(held.surface);
        const auto crossed = [&] {
            const auto one = [&](const Cloth_sample system) { return with<&metal_surface_properties::opacity>(system.lit(held.surface), 1.0F); };
            return with<&metal_surface_properties::opacity, &metal_surface_properties::roughness, &metal_surface_properties::anisotropy>(
                phase_mixed(one(first), one(second), second.cover / whole.cover), optics.opacity, optics.roughness, optics.anisotropy);
        };
        return (supported ? whole.resolved() : whole).over(held, depth, metal::min(first.cover, second.cover) > 0.0F ? crossed() : optics);
    }
};

struct Yarn_irregularity {
    static constexpr constant float steepness = 1.9097F;
    static constexpr constant float deviation = 0.51106F;

    float4 value;
    float4 slope;
    float4 bend;

    static auto drawn(const uint key, const float at) -> Yarn_irregularity {
        const float whole = metal::floor(at);
        const float local = at - whole;
        const uint cell = as_type<uint>(int(whole));
        const auto draw = [&](const uint corner) { return (2.0F * unit_draws(pcg(uint4(key, cell + corner, 0U, 1U))) - 1.0F) / deviation; };
        const float4 first = draw(0U);
        const float4 rise = draw(1U) - first;
        const float rest = local * (1.0F - local);
        return {first + rise * smootherstep(local), rise * (30.0F * rest * rest), rise * (60.0F * rest * (1.0F - 2.0F * local))};
    }

    static auto along(const material_yarn yarn, const uint key, const float length) -> Yarn_irregularity {
        const float phase = length / yarn.reach;
        const Yarn_irregularity near = drawn(key, phase);
        const Yarn_irregularity far = drawn(pcg(uint3(key, 1U, 0U)).x, phase / yarn.drift);
        return {
            M_SQRT1_2_F * (near.value + far.value),
            (M_SQRT1_2_F / yarn.reach) * (near.slope + far.slope / yarn.drift),
            (M_SQRT1_2_F / (yarn.reach * yarn.reach)) * (near.bend + far.bend / (yarn.drift * yarn.drift))
        };
    }

    auto at(const Dual<2> distance, const uint lane) const -> Dual<2> { return distance.mapped(value[lane], slope[lane], bend[lane]); }

    auto girth(const material_yarn& yarn, const Dual<2> distance) const -> Dual<2> { return Unevenness<Dual<2>>{at(distance, 0U)}(yarn.unevenness); }

    auto displacement(const material_yarn yarn, const float pitch, const Dual<2> distance) const -> Dual<2> {
        const Dual<2> shift = yarn.wander * yarn.diameter * at(distance, 1U);
        return pitch > 0.0F ? shift / sqrt(1.0F + squared(shift * (2.0F / pitch))) : shift;
    }
};

struct Yarn_crest {
    Dual<2> x;
    Dual<2> y;
    Dual<2> lift;
    Dual<2> radius;
    Dual<2> dx;
    Dual<2> dy;
    Dual<2> climb;
    Dual<2> widening = 0.0F;

    auto projected(const Dual<2> t) const -> Yarn_crest {
        const auto at = [&](const Dual<2> field) { return t.mapped(field.value, field.slope.x, field.curvature[0].x); };
        return {at(x), at(y), at(lift), at(radius), at(dx), at(dy), at(climb), at(widening)};
    }
};

struct Yarn_path {
    Dual<2> along;
    Dual<2> forward = 0.0F;
    Dual<2> across;
    float2 heading;
    Dual<2> lift;
    float flatness;
    Dual<2> radius;
    Dual<2> crest = 1.0F;
    uint key;
    float2 lay = float2(1.0F, 0.0F);
    float cut = 0.0F;
    float pitch = 0.0F;
    Dual<2> projected_width = 0.0F;

    auto end_face() const -> float { return cut * metal::abs(lay.y); }

    auto projected_run(const material_fiber fiber) const -> float {
        const float span = metal::min(fiber.tuft, fiber.run);
        return cut > 0.0F ? metal::sqrt(metal::mix(fiber.run * fiber.run, span * span, cut * lay.y * lay.y)) : fiber.run;
    }
};

static inline auto strand_width(const Dual<2> distance, const metal::float2x2 footprint) -> Dual<2> {
    const float2 span = distance.slope * footprint;
    return {metal::length(span), distance.curvature * (footprint * safe_normalize(span))};
}

struct Fiber_path {
    Dual<2> across;
    Dual<2> along;
    uint key;
    Dual<2> coherence = 1.0F;
};

struct Yarn_section {
    Dual<2> height;
    float cover;
    float2 edge;
    Fiber_path fibers;
    float2 heading;
    float2 lay;
    float cut;
    float facing;
    float crest;
    float worn;
    float2 wear;
    float slub;
    float shade;
    float along;
    float lift;
    Dual<2> radius;
    float fiber;
    float projected_run;
    float end_face;
    uint key;

    auto area() const -> Dual<2> { return {cover, edge}; }

    auto covered(const Dual<2> share) const -> Yarn_section { return with<&Yarn_section::cover, &Yarn_section::edge>(*this, cover * share.value, edge * share.value + cover * share.slope); }

    auto above(const Yarn_section other, const metal::float2x2 footprint) const -> Dual<2> {
        const Dual<2> gap = height - other.height;
        const Dual<2> spread = sqrt(squared(strand_width(gap, footprint)) + 0.5F * (fiber * fiber + other.fiber * other.fiber));
        return smoothstep(-0.5F, 0.5F, gap / max(spread, FLT_EPSILON));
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

static inline auto laid_in(const Surface_state ground, const Surface_state fibers, const Dual<2> amount) -> Surface_state {
    const float share = amount.value;
    const auto surface = phase_mixed(ground.surface, with<&metal_surface_properties::opacity>(fibers.surface, 1.0F), share);
    return fibers.with<&Surface_state::surface, &Surface_state::height, &Surface_state::coat, &Surface_state::element, &Surface_state::local_visibility>(surface,
        mix(ground.height, fibers.height, amount, 1.0F),
        mix(ground.coat, fibers.coat, amount, 1.0F),
        share > 0.5F ? fibers.element : ground.element,
        metal::mix(ground.local_visibility, fibers.local_visibility, share));
}

inline auto Cloth_sample::bedded(const Surface_state ground) const -> Surface_state {
    const float share = metal::saturate(cover);
    const Cloth_sample layer = cover > 1.0F ? resolved() : *this;
    const auto surface = phase_mixed(ground.surface, with<&metal_surface_properties::opacity>(lit(ground.surface), 1.0F), share);
    const Dual<2> rise(layer.height, ground.stock.differential(float3(layer.grade, 0.0F)));
    return ground.raised(rise).with<&Surface_state::surface, &Surface_state::element, &Surface_state::local_visibility>(
        surface, share > 0.5F ? element : ground.element, ground.local_visibility * metal::saturate(1.0F - share + layer.open));
}

// --- [SETTS]

static inline auto sett_yarns(const material_sett& sett) -> uint {
    return fold(Steps<material_sett_runs>(sett.runs), 0U, [&](const uint run, const uint sum) { return sum + sett.counts[run]; }) * (sett.mirrored != 0U ? 2U : 1U);
}

static inline auto sett_mean(const material_sett& sett, const uint yarns, const float3 own, const packed_float3 (&palette)[material_sett_dyes], const float2 ends) -> float3 {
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

static inline auto fiber_edge_radius(const Dual<2> width) -> Dual<2> { return sqrt(1.0F - (8.0F / 9.0F) * saturate(width)); }

struct Yarn_slub {
    Dual<2> swell;
    float dye;
};

static inline auto yarn_slub(const material_yarn yarn, const uint key, const Dual<2> along) -> Yarn_slub {
    const float cell = metal::max(safe_div(1.0F, yarn.slubs), yarn.slub_length);
    const float first = metal::floor(safe_div(along.value, cell)) - 1.0F;
    return fold(Steps<3U>(yarn.slubs * yarn.slub_length > 0.0F ? 3U : 0U), Yarn_slub{}, [&](const uint index, const Yarn_slub held) {
        const float site = first + float(index);
        const float4 draw = unit_draws(pcg(uint4(key, as_type<uint>(int(site)), 0U, 2U)));
        const float reach = 0.5F * yarn.slub_length * (0.5F + draw.z);
        const Dual<2> t = (along - (site + draw.x) * cell) / reach;
        const Dual<2> s = max(0.0F, 1.0F - squared(t));
        return Yarn_slub{held.swell + (2.0F * draw.w * yarn.slub_swell) * squared(s), held.dye + s.value};
    });
}

static inline auto ply_radius(const material_yarn yarn) -> float {
    const float girth = (1.0F + yarn.ply_press) * metal::sin(M_PI_F / float(metal::max(yarn.plies, 2U)));
    return yarn.plies > 1U ? girth / (1.0F + girth) : 1.0F;
}

static inline auto yarn_section(const material_yarn yarn, const Yarn_path path, const metal::float2x2 footprint) -> Yarn_section {
    const Yarn_irregularity changes = Yarn_irregularity::along(yarn, path.key, path.along.value);
    const Yarn_slub slub = yarn_slub(yarn, path.key, path.along);
    const Dual<2> thickness = changes.girth(yarn, path.along) * (1.0F + slub.swell);
    const Dual<2> radius = path.radius * thickness * metal::rsqrt(path.flatness);
    const Dual<2> across = path.across - changes.displacement(yarn, path.pitch, path.along);
    const Dual<2> reached = length(path.forward, across);
    const Dual<2> pixel = path.projected_width.value > 0.0F ? path.projected_width : strand_width(reached.value > 0.0F ? reached : across, footprint);
    const Dual<2> fringe = max(yarn.looseness * radius, max(pixel, 0.5F * yarn.fiber.diameter));

    const auto spun = [&]() -> Yarn_section {
        const float end_face = path.end_face();
        const Dual<2> squash = path.flatness * (1.0F - end_face) / sqrt(thickness);
        const Dual<2> rim = fiber_edge_radius(fringe / radius);
        const Dual<2> scale = reached.value > radius.value * rim.value ? rim / reached : 1.0F / radius;
        const Dual<2> u = path.forward * scale;
        const Dual<2> v = across * scale;
        const Dual<2> facing = sqrt(1.0F - squared(v));
        const Dual<2> dome = sqrt(1.0F - (squared(u) + squared(v)));
        const auto angle_of = [](const Dual<2> sine) {
            const float value = metal::clamp(sine.value, -1.0F, 1.0F);
            const float rate = metal::abs(value) < 1.0F ? metal::rsqrt(1.0F - value * value) : 0.0F;
            return sine.mapped(metal::asin(value), rate, value * rate * rate * rate);
        };
        struct Ply {
            Dual<2> arc;
            Dual<2> outline;
            Dual<2> coherence;
            float radius;
            uint index;
        };
        const Dual<2> angle = angle_of(v) - math_tau * yarn.ply_twist * path.along;
        const Dual<2> offset = across / radius;
        const auto twisted = [&]() -> Ply {
            const float plies = float(metal::min(yarn.plies, uint(material_yarn_plies)));
            const float sector = math_tau / plies;
            const float width = ply_radius(yarn);
            const Dual<2> rotated = angle + math_tau * unit_draws(pcg(uint3(path.key, 2U, 0U))).x;
            const float strand = metal::round(rotated.value / sector);
            const Dual<2> turn = rotated - sector * strand;
            const float2 lobe = (1.0F - width) * bearing(turn.value);
            const Dual<2> outward = turn.mapped(lobe.x, -lobe.y, -lobe.x);
            const Dual<2> aside = turn.mapped(lobe.y, lobe.x, -lobe.y);
            const Dual<2> shoulder = min(0.5F * fringe / radius, width);
            const Dual<2> chord = sqrt(max(width * width - squared(aside), squared(shoulder)));
            const Dual<2> opening = 1.0F + outward / chord;
            const Dual<2> outline = mix(outward + chord, 1.0F, yarn.looseness);
            const Dual<2> arc = angle_of(aside / width) + turn + opening * (offset - v) / facing;
            const Dual<2> span = max(strand_width(rotated, footprint), fringe / radius);
            const Dual<2> coherence = smoothstep(0.0F, 1.0F, (sector - 2.0F * abs(turn)) / span);
            return {arc, outline, coherence, width, as_type<uint>(int(strand - plies * metal::floor(strand / plies)))};
        };
        const Ply ply = yarn.plies > 1U ? twisted() : Ply{angle + (offset - v) / facing, 1.0F, 1.0F, 1.0F, 0U};
        const float girth = 0.5F * yarn.diameter * metal::rsqrt(path.flatness) * ply.radius;
        const float leaning = math_tau * yarn.twist * girth;
        const float lay = metal::rsqrt(1.0F + leaning * leaning);
        const Dual<2> elevation = (radius - u * path.forward - v * across) / dome;
        const Dual<2> azimuth = mix(ply.arc, offset, end_face);
        const uint key = pcg(uint3(path.key, ply.index, 3U)).x;
        const Fiber_path fibers{girth * lay * (azimuth - math_tau * yarn.twist * path.along), path.along / lay, key, ply.coherence};

        const float run = path.projected_run(yarn.fiber);
        const float2 tuft = yarn.fiber.diameter * float2(yarn.fiber.tuft, run);
        const Dual<2> gap = (radius * ply.outline - reached) / fringe;
        const Dual<2> parted = yarn.fiber.clumping * noise_visibility(pixel / tuft.x) * float(yarn.looseness > 0.0F) * ply.coherence * smoothstep(-1.0F, -0.5F, gap);
        const auto strayed = [&] {
            const auto at = placed(float2(0.0F), footprint).moved({{{fibers.across / tuft.x, fibers.along / tuft.y}}});
            return (parted * metal::rsqrt(20.0F) / noise_deviation) * gradient_noise(key)(at).without_unresolved_variance();
        };
        const Dual<2> stray = parted.value > 0.0F ? strayed() : Dual<2>();
        const Dual<2> coverage = smoothstep(-0.5F, 0.5F, (gap + stray) / sqrt(1.0F - squared(parted)));
        const Dual<2> worn = min(yarn.abrasion * path.crest * (1.0F - squared(v)), 0.5F * path.radius);
        return {
            .height = path.lift + squash * elevation * ply.outline,
            .cover = coverage.value,
            .edge = coverage.slope,
            .fibers = fibers,
            .heading = path.heading,
            .lay = path.lay,
            .cut = path.cut,
            .facing = facing.value,
            .crest = path.crest.value,
            .worn = worn.value,
            .wear = worn.slope,
            .slub = metal::saturate(slub.dye),
            .shade = changes.value.z,
            .along = path.along.value,
            .lift = path.lift.value,
            .radius = path.radius,
            .fiber = yarn.fiber.diameter,
            .projected_run = run,
            .end_face = end_face,
            .key = path.key
        };
    };
    return radius.value > 0.0F && reached.value < radius.value + fringe.value ? spun() : Yarn_section{};
}

// --- [YARN_CRESTS]

template <uint Count, typename Curve>
static inline auto sample_yarn_crest(
    const Curve curve, const Dual<2> x, const Dual<2> y, const float start, const float span, const float length, const float flatness, const metal::float2x2 footprint, const uint key) -> Yarn_path {
    const float step = span / float(Count);
    const float stop = start + span;
    const float pixel = metal::max(metal::length(footprint[0]), metal::length(footprint[1]));
    const auto point = [&](const float t) {
        const Yarn_crest at = curve(Dual<2>(t));
        return float4(at.x.value - x.value, at.y.value - y.value, at.lift.value, at.radius.value);
    };

    struct Closest {
        float4 previous;
        float level;
        float parameter;
    };

    const auto segment = [&](const uint index, const Closest best) -> Closest {
        const float first = start + step * float(index);
        const float4 next = point(first + step);
        const float4 edge = next - best.previous;
        const float run = metal::length_squared(edge.xy);
        const float along = metal::saturate(safe_div(-metal::dot(best.previous.xy, edge.xy), run, float(edge.z > 0.0F)));
        const float4 middle = best.previous + along * edge;
        const float square = middle.w * middle.w / flatness - metal::length_squared(middle.xy);
        const float slant = metal::length(float2(flatness * metal::sqrt(run), edge.z));
        const float incline = safe_div(edge.z, slant);
        const float reach = metal::sqrt(metal::max(square, 0.0F));
        const float crest = metal::saturate(along + incline * safe_div(reach, metal::sqrt(run)));
        const float4 top = best.previous + crest * edge;
        const float radius = top.w * metal::rsqrt(flatness);
        const float gap = radius * radius - metal::length_squared(top.xy);
        const float width = radius * metal::min(radius, pixel);
        const float extent = metal::length(float2(gap, width));
        const float dome = gap < 0.0F ? safe_div(width, metal::sqrt(2.0F * (extent - gap))) : metal::sqrt(0.5F * (extent + gap));
        const float level = top.z + flatness * (2.0F * dome + safe_div(gap, dome, -INFINITY)) / 3.0F;
        return level > best.level ? Closest{next, level, first + step * crest} : Closest{next, best.level, best.parameter};
    };
    const float coarse = fold(Steps<Count>(), Closest{point(start), -INFINITY, start}, segment).parameter;
    const auto balance = [&](const Yarn_crest at, const Dual<2> u, const Dual<2> v) {
        const Dual<2> dx = u - at.x;
        const Dual<2> dy = v - at.y;
        const Dual<2> radius = at.radius * metal::rsqrt(flatness);
        const Dual<2> square = squared(radius) - squared(dx) - squared(dy);
        const Dual<2> width = radius * min(radius, pixel);
        const Dual<2> extent = sqrt(squared(square) + squared(width));
        const Dual<2> dome = square.value < 0.0F ? width / sqrt(2.0F * (extent - square)) : sqrt(0.5F * (extent + square));
        return at.climb * dome + at.radius * at.widening + flatness * (dx * at.dx + dy * at.dy);
    };

    struct Bracket {
        float lower;
        float t;
        float upper;
    };

    const auto refined = [&](const uint, const Bracket search) -> Bracket {
        const Yarn_crest at = curve(Dual<2>::variable(search.t, 0));
        const Dual<2> slope = balance(at, x.value, y.value);
        const float lower = slope.value > 0.0F ? search.t : search.lower;
        const float upper = slope.value < 0.0F ? search.t : search.upper;
        const float next = search.t - safe_div(slope.value, slope.slope.x);
        const float t = slope.slope.x < 0.0F && next >= lower && next <= upper ? next : 0.5F * (lower + upper);
        return t == search.t ? Bracket{t, t, t} : Bracket{lower, t, upper};
    };
    const Bracket initial{metal::max(start, coarse - step), coarse, metal::min(stop, coarse + step)};
    const float peak = fold(Steps<6U>(), initial, refined, [](const Bracket search) { return search.lower < search.upper; }).t;
    const Yarn_crest frame = curve(Dual<2>::variable(peak, 0));
    const float stiffness = -balance(frame, x.value, y.value).slope.x;
    const auto position = [&] {
        const auto shift = [&](const Dual<2> phase) { return balance(frame.projected(phase), x, y) / stiffness; };
        const Dual<2> tangent(peak, shift(peak).slope);
        return Dual<2>(peak, tangent.slope, shift(tangent).curvature);
    };
    const Dual<2> t = peak > start && peak < stop && stiffness > 0.0F ? position() : Dual<2>(peak);
    const Yarn_crest center = frame.projected(t);
    const Dual<2> speed = sqrt(squared(center.dx) + squared(center.dy));
    const Dual<2> cosine = speed.value > 0.0F ? center.dx / speed : Dual<2>(1.0F);
    const Dual<2> sine = speed.value > 0.0F ? center.dy / speed : Dual<2>();
    const Dual<2> dx = x - center.x;
    const Dual<2> dy = y - center.y;
    const auto normal = gradient(y) * cosine - gradient(x) * sine;
    return {
        .along = length * t,
        .forward = dx * cosine + dy * sine,
        .across = dy * cosine - dx * sine,
        .heading = float2(cosine.value, sine.value),
        .lift = center.lift,
        .flatness = flatness,
        .radius = center.radius,
        .key = key,
        .projected_width = sqrt(squared(dot(normal, footprint[0])) + squared(dot(normal, footprint[1])))
    };
}

// --- [FIBERS]

static inline auto sample_resolved_fibers(const material_fiber fiber, const Fiber_path section, const Dual<2> width) -> Fiber_bundle {
    const Dual<2> run = section.along / (fiber.run * fiber.diameter);
    const float bend = fiber.disorder / Yarn_irregularity::steepness;
    const Dual<2> rim = fiber_edge_radius(max(2.0F * width, FLT_EPSILON));
    return fold(Steps<2U>(), Fiber_bundle{}, [&](const uint layer, const Fiber_bundle held) {
        const Yarn_irregularity sway = Yarn_irregularity::drawn(section.key + layer, run.value);
        const float side = 1.0F - 2.0F * float(layer);
        const Dual<2> place = (section.across + side * fiber.disorder * section.along) / fiber.diameter + bend * fiber.run * sway.at(run, 0U);
        const float whole = metal::floor(place.value);
        const Dual<2> local = 2.0F * (place - whole) - 1.0F;
        const auto draw = [&](const float cell) { return unit_draws(pcg(uint4(section.key, as_type<uint>(int(cell)), layer, 5U))).xyz; };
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
    const Dual<2> across = section.across / pitch;
    const Dual<2> along = section.along / run;
    const float first = metal::floor(across.value) - float(neighbors / 2U);
    const Dual<2> height = fiber.relief * pitch;
    const Dual<2> spread = 0.5F * fiber.clumping / sqrt(tuft);
    const float2 cohesion = metal::sqrt(float2(1.0F - end_face, end_face));
    const auto at = placed(float2(0.0F), footprint);
    return fold(Steps<neighbors>(), Fiber_course{}, [&](const uint index, const Fiber_course held) {
        const float number = first + float(index);
        const uint4 key = pcg(uint4(section.key, as_type<uint>(int(number)), 0U, 6U));
        const float4 draw = unit_draws(key);
        const Yarn_irregularity curl = Yarn_irregularity::drawn(key.y, along.value + draw.z);
        const Dual<2> width = 0.5F + 0.5F * draw.x + 0.5F * spread * curl.at(along, 2U);
        const Dual<2> center = number + 0.5F + 0.5F * (draw.y - 0.5F) + bend * curl.at(along, 0U);
        const Dual<2> offset = (across - center) / width;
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

// --- [YARN_APPEARANCE]

static inline auto exposed_core(const material_yarn yarn, const float crest) -> float {
    const float worn = yarn.dye_depth > 0.0F ? metal::smoothstep(yarn.dye_depth, yarn.dye_depth + yarn.fiber.diameter, yarn.abrasion * crest) : 0.0F;
    return metal::mix(yarn.core_share * crest, 1.0F, worn);
}

static inline auto average_yarn_width(const material_yarn yarn) -> float { return yarn.diameter * (1.0F + (8.0F / 15.0F) * metal::saturate(yarn.slubs * yarn.slub_length) * yarn.slub_swell); }

static inline auto average_yarn_color(const material_yarn yarn, const float3 dyed, const float crest = 1.0F) -> float3 {
    const float thick = metal::saturate(yarn.slubs * yarn.slub_length);
    const float share = yarn.slub_share * thick * (2.0F / 3.0F + (16.0F / 35.0F) * yarn.slub_swell) * yarn.diameter / average_yarn_width(yarn);
    const float3 spun = metal::mix(metal::mix(dyed, float3(yarn.blend), yarn.blend_share), float3(yarn.slub_color), share);
    const float depth = yarn.abrasion * crest;
    const auto worn = [&] {
        const float cut = depth - yarn.dye_depth;
        const float2 edge = metal::sqrt(metal::max(float2(cut - yarn.fiber.diameter, cut), 0.0F) / depth);
        const float middle = 0.5F * (edge.x + edge.y);
        const float radius = 0.5F * (edge.y - edge.x);
        const auto shown = [&](const float x) { return exposed_core(yarn, crest * (1.0F - x * x)); };
        const auto pair = [&](const float node) { return shown(middle - radius * node) + shown(middle + radius * node); };
        const float transition = 0.568888889F * shown(middle) + 0.478628670F * pair(0.538469310F) + 0.236926885F * pair(0.906179846F);
        const float rim = (1.0F - edge.y) * (1.0F - edge.y) * (2.0F + edge.y) / 3.0F;
        return edge.x + radius * transition + yarn.core_share * crest * rim;
    };
    const float core = yarn.dye_depth > 0.0F && depth > yarn.dye_depth ? worn() : (2.0F / 3.0F) * crest * yarn.core_share;
    return metal::mix(spun, float3(yarn.core), core);
}

static inline auto sample_fiber_course(
    const material_fiber fiber, const Fiber_path fibers, const Dual<2> breadth, const Dual<2> tuft, const Dual<2> squeezed, const metal::float2x2 footprint, const float end_face) -> Fiber_course {
    constexpr uint most = 4U;
    constexpr float growth = 4.0F;
    const Dual<2> span = max(squeezed / tuft, strand_width(fibers.along, footprint) / (fiber.run * fiber.diameter));
    const Dual<2> seen = noise_visibility(span / 1.5F);
    const Dual<2> gathered = fiber.clumping > 0.0F ? 1.0F - exp(metal::log(1.0F - fiber.clumping) * tuft) : Dual<2>();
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
            const auto at = placed(float2(0.0F), footprint).moved({{{(fibers.across + lean * fibers.along) / size, fibers.along / (fiber.run * size)}}});
            const Dual<2> noise = gradient_noise(fibers.key + octave)(at);
            const Dual<2> weight = saturate(octaves - float(octave)) * noise_visibility(squeezed / (2.0F * wide));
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

static inline auto shade_yarn_section(const material_yarn yarn, const Yarn_section section, const float3 dyed, const metal::float2x2 footprint) -> Cloth_sample {
    const material_fiber fiber = with<&material_fiber::run>(yarn.fiber, section.projected_run);
    const Fiber_path fibers = section.fibers;
    const Dual<2> squeezed = strand_width(fibers.across, footprint) / fiber.diameter;
    const Dual<2> finest = noise_visibility(squeezed);
    const Fiber_bundle fine = finest.value > 0.0F ? sample_resolved_fibers(fiber, fibers, squeezed) : Fiber_bundle{};
    const Fiber_course bundles = sample_fiber_course(fiber, fibers, 2.0F * section.radius, fiber.tuft, squeezed, footprint, section.end_face);
    const float clumping = fiber.clumping * fibers.coherence.value;
    const auto gathered = [&](const float amount) {
        const auto among = [&] {
            return normal_survival((normal_quantile(1.0F - metal::min(amount, 1.0F)) - clumping * bundles.dye) * metal::rsqrt(1.0F - clumping * clumping * metal::saturate(bundles.variance)));
        };
        const float parts = amount > 0.0F ? among() : 0.0F;
        return metal::mix(parts, float(fine.rank < parts), finest.value * fibers.coherence.value);
    };
    const float crest = section.crest * section.facing * section.facing;
    const float3 spun = metal::mix(metal::mix(dyed, float3(yarn.blend), gathered(yarn.blend_share)), float3(yarn.slub_color), gathered(yarn.slub_share * section.slub));
    const float3 mixed = metal::mix(spun, float3(yarn.core), gathered(exposed_core(yarn, crest)));
    const float variances = metal::saturate(bundles.variance) + finest.value * finest.value / 3.0F;
    const float mottle = fiber.mottle * fibers.coherence.value;
    const float tone = yarn.shade * (section.shade - 0.5F * yarn.shade) + mottle * (bundles.tone + finest.value * fine.tone - 0.5F * mottle * variances);
    const float3 color = mixed * metal::exp(tone);

    const Dual<2> height = section.height + fibers.coherence * (bundles.rise + finest * fine.rise) - Dual<2>(section.worn, section.wear);
    const float3 normal = metal::normalize(float3(-height.slope, 1.0F));
    const float2 side = fibers.across.slope - bundles.drift * fibers.along.slope;
    const float2 along = metal::any(side != 0.0F) ? safe_normalize(float2(side.y, -side.x)) : section.heading;
    const float2 direction = metal::dot(along, section.heading) < 0.0F ? -along : along;
    const float3 laid = metal::normalize(float3(direction, metal::dot(direction, height.slope)));
    const float3 tangent = safe_normalize(metal::mix(laid, float3(section.lay.x * direction, section.lay.y), section.cut));
    const float packing = 0.5F * fiber.roundness * fiber.roundness * metal::max(1.0F - finest.value, fiber.roughness * fiber.roughness);
    return Cloth_sample::lying(fiber, color, tangent, normal, height, packing, section.key);
}

static inline auto yarn_rounding(const material_yarn yarn, const float flatness, const float exposed) -> float {
    const float edge = metal::min3(fiber_edge_radius(metal::max(yarn.looseness, yarn.fiber.diameter * metal::sqrt(flatness) / yarn.diameter)), exposed, 1.0F - 0x1p-16F);
    const float fringe = (exposed - edge) * edge * edge / (1.0F - edge * edge);
    return flatness * flatness * (metal::atanh(edge) - edge + fringe) / exposed;
}

static inline auto average_yarn_appearance(const material_yarn yarn, const float3 dyed, const float2 heading, const float climb, const float compression, const float exposed = 1.0F) -> Cloth_sample {
    const float2 aside(-heading.y, heading.x);
    const float lay = 0.25F * M_PI_F * M_PI_F * yarn.diameter * (yarn.ply_twist + yarn.twist * ply_radius(yarn));
    const float rounded = yarn_rounding(yarn, 1.0F - compression, exposed);
    const float3 color = average_yarn_color(yarn, dyed);
    const Cloth_sample level =
        Cloth_sample::lying(yarn.fiber, color, metal::normalize(float3(heading + lay * aside, 0.0F)), float3(0.0F, 0.0F, 1.0F), 0.0F, 0.5F * yarn.fiber.roundness * yarn.fiber.roundness, 0U);
    return with<&Cloth_sample::power>(level, level.power + float3(rounded * aside * aside + climb * climb * heading * heading, rounded * aside.x * aside.y + climb * climb * heading.x * heading.y));
}

// --- [YARN_VISIBILITY]

static inline auto fiber_horizon(const float gap, const float aperture) -> float { return safe_div(gap * gap, aperture * aperture + gap * gap); }

template <size_t Count, typename Shade>
static inline auto composite_yarn_sections(const metal::array<Yarn_section, Count> sections, const Shade shade, const metal::float2x2 footprint, const Dual<2> mask = 1.0F) -> decltype(shade(0U)) {
    struct Stack {
        decltype(shade(0U)) sample;
        Dual<2> weight;
        Dual<2> cover;
    };

    const auto area = [&](const uint index) { return sections[index].area() * mask; };
    const Stack visible = fold(Steps<uint(Count)>(), Stack{}, [&](const uint index, const Stack sum) __attribute__((always_inline)) {
        const Dual<2> own = area(index);
        const Dual<2> light = fold(Steps<uint(Count)>(), own, [&](const uint other, const Dual<2> held) {
            return other != index && sections[other].cover * held.value > 0.0F ? held * (1.0F - area(other) * sections[other].above(sections[index], footprint)) : held;
        });
        return Stack{light.value > 0.0F ? sum.sample + shade(index) * light : sum.sample, sum.weight + light, sum.cover + (1.0F - sum.cover) * own};
    });
    return visible.weight.value > 0.0F ? visible.sample * (visible.cover / visible.weight) : decltype(shade(0U)){};
}

// --- [FILTERING]

template <uint Finest, typename Near, typename Far>
static inline auto sample_filtered_cloth(const Surface_location at, const float feature, const Near near, const Far far, const Dual<2> unresolved = 0.0F, const float aperture = 0.0F)
    -> decltype(far(0.0F)) {
    constexpr float resolved = 0.4F;
    const float width = at.footprint();
    const float2 lengths(metal::length(at.dx), metal::length(at.dy));
    const float2 wanted = lengths / metal::max(resolved * feature, FLT_MIN);
    const float2 samples = metal::max(wanted, safe_div(2.0F * lengths, float2(aperture)));
    const uint2 sides = uint2(metal::clamp(metal::ceil(samples), 1.0F, float(Finest)));
    const uint count = sides.x * sides.y;
    const float filtered = feature > 0.0F ? metal::smoothstep(0.7F, 1.0F, metal::max(wanted.x, wanted.y) / float(Finest)) : 1.0F;
    const Dual<2> distance = mix(filtered, 1.0F, unresolved);
    const auto close = [&] {
        const metal::float2x2 footprint(at.dx.xy / float(sides.x), at.dy.xy / float(sides.y));
        return fold(Steps<Finest * Finest>(count), decltype(far(0.0F)){}, [&](const uint tap, const decltype(far(0.0F)) sum) {
            const float2 shift = (float2(tap % sides.x, tap / sides.x) + 0.5F) / float2(sides) - 0.5F;
            return sum + near(at.point.xy + at.dx.xy * shift.x + at.dy.xy * shift.y, footprint);
        }) * ((1.0F - distance) / float(count));
    };
    const auto seen = distance.value < 1.0F ? close() : decltype(far(0.0F)){};
    return distance.value > 0.0F ? seen + far(width) * distance : seen;
}

// --- [LOOSE_FIBERS]

inline auto material_fiber::operator()(const Dual<2> across, const Dual<2> along, const Dual<2> breadth, const uint element) const -> Strand_texture {
    const auto resolved = [&]() -> Strand_texture {
        const Fiber_path path{across, along, element};
        const Dual<2> count = min(tuft, max(1.0F, breadth / diameter));
        const metal::float2x2 pixel(1.0F);
        const Dual<2> width = strand_width(across, pixel) / diameter;
        const Fiber_course course = sample_fiber_course(*this, path, breadth, count, width, pixel, 0.0F);
        const Dual<2> seen = noise_visibility(max(width, strand_width(along, pixel) / (diameter * run)));
        const Fiber_bundle fine = seen.value > 0.0F ? sample_resolved_fibers(*this, path, width) : Fiber_bundle{};
        const Dual<2> rise = course.rise + seen * fine.rise;
        const auto lost = rise.slope_covariance;
        const float power = course.variance + seen.value * seen.value / 3.0F;
        const float tone = mottle * (course.tone + seen.value * fine.tone - 0.5F * mottle * power);
        return {rise, float3(lost[0].x, lost[1].y, lost[0].y), tone, course.drift};
    };
    return diameter * run > 0.0F ? resolved() : Strand_texture{};
}

static inline auto laid_fibers(
    const Surface_state held, const Strand_sample sample, const material_fiber fiber, const float3 color, const float2 tangent, const float open, const float2 inclination = 0.0F) -> Surface_state {
    const float cover = sample.coverage();
    const Strand_texture detail = sample.texture;
    const Dual<2> rise = sample.height + detail.rise.field();
    const float2 grade = metric_relief(held.stock, rise).slope + inclination;
    const float2 way = tangent + safe_div(detail.drift, cover) * float2(-tangent.y, tangent.x);
    const float3 heading = safe_normalize(float3(way, metal::dot(way, grade)));
    const float3 facing = metal::normalize(float3(-grade, 1.0F));
    const float tone = safe_div(detail.tone, cover);
    const Cloth_sample laid = Cloth_sample::lying(fiber, color * metal::exp(tone), heading, facing, 0.0F, 0.5F * fiber.roundness * fiber.roundness, sample.element);
    const auto surface = phase_mixed(held.surface, laid.lit(held.surface), cover);
    return held.raised(rise).with<&Surface_state::surface, &Surface_state::local_visibility>(
        roughened(surface, sample.spread + detail.spread, held.stock), held.local_visibility * metal::mix(1.0F, open, cover));
}

template <uint Candidates>
inline auto material_hairs::brushed(const Surface_state held, const Dual<2> opacity) const -> Cloth_layer {
    const float3 tint = metal::mix(held.surface.base.rgb, float3(color), paling);
    const auto loose = [&]() -> Cloth_layer {
        const material_strands curled = with<&material_strands::curvature_spread>(strands, metal::length(float2(curl, strands.curvature_spread)));
        const Strand_sample sample = curled.drawn<Candidates>(straight_guide(held.stock, 0.0F), fiber);
        const Dual<2> rise = lift * (1.0F - lie) * sample.loft;
        const auto laid = laid_fibers(held, with<&Strand_sample::height>(sample, sample.height + rise), fiber, tint, sample.direction(held.stock), 1.0F - fiber_horizon(rise.value, strands.length));
        return {laid, mix(opacity, 1.0F, sample.area())};
    };
    const Cloth_layer layer = strands.active() ? loose() : Cloth_layer{held, opacity};
    const Surface_state covered = layer.state;
    const auto fine = [&] {
        const float inherited = (1.0F - fuzz) * covered.surface.fuzz.a;
        const float share = fuzz / (inherited + fuzz);
        const float3 dyed = metal::mix(covered.surface.fuzz.rgb, tint, share);
        const float roughness = metal::mix(covered.surface.fuzz_roughness, lie, share);
        return covered.with<&Surface_state::surface>(with<&metal_surface_properties::fuzz, &metal_surface_properties::fuzz_roughness>(covered.surface, float4(dyed, inherited + fuzz), roughness));
    };
    return {fuzz > 0.0F ? fine() : covered, layer.opacity};
}

inline auto material_hairs::operator()(const Surface_state held) const -> Surface_state { return brushed(held, held.surface.opacity).state; }

#endif
