#pragma once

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
} material_fiber;

typedef struct material_yarn {
    simd_float4 color COLOR("Color of a mass of the fibers, linear Rec.709");
    simd_float4 blend COLOR("Color of a second fiber spun among them, then its share");
    simd_float4 core COLOR("Color of the fibers dye never reached, then the share of a crest wear laid bare");
    material_fiber fiber;
    float diameter PARAMETER(parameter_unit_meter, 0.00001F, 0.05F, "Mean diameter of the round, unpressed yarn") USUAL(0.0001F, 0.003F);
    uint32_t plies PARAMETER(parameter_unit_one, 0, 8, "Strands twisted into the yarn, a single one below 2");
    float ply_twist PARAMETER(parameter_unit_per_meter, -5000.0F, 5000.0F, "Turns of the plies about each other, Z-twist above 0") USUAL(-800.0F, 800.0F);
    float twist PARAMETER(parameter_unit_per_meter, -5000.0F, 5000.0F, "Turns of the fibers about their ply, Z-twist above 0") USUAL(-1200.0F, 1200.0F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of thickness over its mean") USUAL(0.02F, 0.3F);
    float reach PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Length over which thickness changes") USUAL(0.005F, 0.05F);
    float slubs PARAMETER(parameter_unit_per_meter, 0.0F, 1000.0F, "Thick places per meter") USUAL(0.0F, 30.0F);
    float slub_length PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Length of a thick place") USUAL(0.003F, 0.05F);
    float slub_swell PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Thickness a thick place gains over the mean") USUAL(0.3F, 1.5F);
    float looseness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the radius that is loose fiber, which frays the outline and hides the plies") USUAL(0.02F, 0.4F);
    float shade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of tone between one yarn and the next, and along each") USUAL(0.0F, 0.2F);
    float wander PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of a yarn's place over its diameter") USUAL(0.0F, 0.2F);
} material_yarn;

typedef struct ROLE(finish, 0.05F) material_hairs {
    material_strands strands MEANING("Loose fibers over the cloth");
    simd_float4 color COLOR("Color of a loose fiber, linear Rec.709, then its share against the color of the cloth under it");
    float lift PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Height the farthest loose fiber stands at") USUAL(0.0F, 0.002F);
    float fuzz PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the cloth under fibers too fine to see one by one") USUAL(0.0F, 0.4F);
    float lie PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How flat those fibers lie, upright at 0") USUAL(0.2F, 0.7F);
    STAGE
} material_hairs;

#ifdef __METAL_VERSION__

#include "../../shading/procedural.h"
#include "../../shading/microflake.h"

struct Cloth_sample {
    float4 color;
    float4 normal;
    float4 spread;
    float4 axial;
    float4 lateral;
    float gloss;
    float lead;
    uint element;

    friend auto operator+(const Cloth_sample a, const Cloth_sample b) -> Cloth_sample {
        return {a.color + b.color, a.normal + b.normal, a.spread + b.spread, a.axial + b.axial, a.lateral + b.lateral, a.gloss + b.gloss, metal::max(a.lead, b.lead), b.lead > a.lead ? b.element : a.element};
    }

    friend auto operator*(const Cloth_sample a, const float weight) -> Cloth_sample {
        return {a.color * weight, a.normal * weight, a.spread * weight, a.axial * weight, a.lateral * weight, a.gloss * weight, a.lead * weight, a.element};
    }

    static auto lying(const material_fiber fiber, const float3 color, const float3 tangent, const float4 surface, const float packing, const uint element) -> Cloth_sample {
        const float loose = metal::min(fiber.disorder * fiber.disorder, 1.0F);
        return {float4(color, 1.0F), surface, float4(surface.xy * surface.xy, surface.x * surface.y, fiber.passing), float4(metal::mix(tangent * tangent, 1.0F / 3.0F, loose), fiber.ior), float4((1.0F - loose) * tangent.yxx * tangent.zzy, packing), fiber.roughness, 1.0F, element};
    }

    auto flakes() const -> shading::Microflakes {
        return shading::Microflakes::fibers(metal::float3x3(float3(axial.x, lateral.z, lateral.y), float3(lateral.z, axial.y, lateral.x), float3(lateral.y, lateral.x, axial.z)) * (1.0F / color.a), gloss / color.a);
    }

    auto over(const Surface_state held, const float depth) const -> Surface_state {
        constexpr float steepest = 0.05F;
        const auto covered = [&] {
            const Cloth_sample mean = *this * (1.0F / color.a);
            const float upright = 1.0F / metal::max(mean.normal.z, steepest);
            const float2 slope = -mean.normal.xy * upright;
            const metal::float3x3 area = flakes().area;
            const float3 lobe = mean.lateral.w * float3(area[0].x, area[1].y, area[0].y) / area[2].z;
            const float3 power = mean.spread.xyz * upright * upright - float3(slope * slope, slope.x * slope.y) + lobe;
            const float total = power.x + power.y;
            auto surface = held.surface;
            surface.base = float4(metal::saturate(mean.color.rgb), 1.0F);
            surface.diffuse_roughness = 1.0F;
            surface.roughness = metal::sqrt(metal::sqrt(metal::saturate(total)));
            surface.anisotropy = safe_div(float2(power.x - power.y, 2.0F * power.z), float2(total));
            surface.ior = mean.axial.w;
            surface.opacity = metal::saturate(color.a);
            surface.thin_wall = float(mean.spread.w > 0.0F);
            surface.subsurface = float4(surface.base.rgb, mean.spread.w);
            return held.raised(Dual<2>(mean.normal.w, held.stock.differential(float3(slope, 0.0F)))).with<&Surface_state::surface, &Surface_state::element>(surface, element);
        };
        const auto open = [&] {
            auto surface = held.surface;
            surface.opacity = 0.0F;
            return held.raised(-depth).with<&Surface_state::surface>(surface);
        };
        return color.a > 0.0F ? covered() : open();
    }
};

struct Crossed_sample {
    Cloth_sample first;
    Cloth_sample second;

    friend auto operator+(const Crossed_sample a, const Crossed_sample b) -> Crossed_sample { return {a.first + b.first, a.second + b.second}; }

    friend auto operator*(const Crossed_sample a, const float weight) -> Crossed_sample { return {a.first * weight, a.second * weight}; }

    auto over(const Surface_state held, const float depth) const -> Surface_state {
        const Cloth_sample whole = first + second;
        const Surface_state laid = whole.over(held, depth);
        const auto crossed = [&] {
            const auto lit = [&](const Cloth_sample one) {
                auto surface = one.over(held, depth).surface;
                surface.opacity = 1.0F;
                return surface;
            };
            auto surface = phase_mixed(lit(first), lit(second), second.color.a / whole.color.a);
            surface.opacity = laid.surface.opacity;
            return laid.with<&Surface_state::surface>(surface);
        };
        return metal::min(first.color.a, second.color.a) > 0.0F ? crossed() : laid;
    }
};

struct Undulation {
    float4 value;
    float4 slope;
};

struct Yarn_path {
    float along;
    float2 offset;
    float2 heading;
    float lift;
    float climb;
    float flatness;
    float radius;
    float crest;
    uint key;
};

struct Yarn_section {
    Yarn_path path;
    float4 wander;
    float height;
    float2 slope;
    float cover;
    float radius;
    float2 place;
    metal::float2x2 rates;
    float3 tangent;
    float facing;
    uint key;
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

// --- [VARIATION]

static inline auto fiber_visibility(const float span) -> float { return 1.0F - metal::smoothstep(0.5F, 1.0F, span); }

static inline auto undulation(const uint key, const float at) -> Undulation {
    constexpr float deviation = 0.4915F;
    const float whole = metal::floor(at);
    const float local = at - whole;
    const uint cell = as_type<uint>(int(whole));
    const auto draw = [&](const uint corner) { return (2.0F * unit_draws(pcg(uint4(key, cell + corner, 0U, 1U))) - 1.0F) / deviation; };
    const float4 first = draw(0U);
    const float4 rise = draw(1U) - first;
    const float rest = local * (1.0F - local);
    return {first + rise * smootherstep(local), rise * (30.0F * rest * rest)};
}

static inline auto yarn_wander(const material_yarn yarn, const uint key, const float along) -> Undulation {
    constexpr float octave = 5.3F;
    const Undulation near = undulation(key, along / yarn.reach);
    const Undulation far = undulation(pcg(uint3(key, 1U, 0U)).x, along / (octave * yarn.reach));
    return {M_SQRT1_2_F * (near.value + far.value), M_SQRT1_2_F * (near.slope + far.slope / octave) / yarn.reach};
}

static inline auto yarn_slub(const material_yarn yarn, const uint key, const float along) -> float2 {
    const float cell = metal::max(1.0F / yarn.slubs, 2.0F * yarn.slub_length);
    const float place = along / cell;
    const float first = metal::floor(place - 0.5F);
    return fold(Steps<2U>(yarn.slubs * yarn.slub_length > 0.0F ? 2U : 0U), float2(0.0F), [&](const uint index, const float2 held) {
        const float site = first + float(index);
        const float4 draw = unit_draws(pcg(uint4(key, as_type<uint>(int(site)), 0U, 2U)));
        const float reach = yarn.slub_length * (0.5F + draw.z);
        const float t = metal::clamp((place - site - draw.x) * cell / reach, -1.0F, 1.0F);
        const float s = 1.0F - t * t;
        return draw.y < cell * yarn.slubs ? held + 2.0F * draw.w * yarn.slub_swell * float2(s * s, -4.0F * t * s / reach) : held;
    });
}

// --- [SECTIONS]

static inline auto yarn_section(const material_yarn yarn, const Yarn_path path, const float pixel) -> Yarn_section {
    constexpr float limb = 0.985F;
    constexpr float overlap = 1.3F;
    constexpr float tuft = 3.0F;
    constexpr float aspect = 0.25F;
    const Undulation wander = yarn_wander(yarn, path.key, path.along);
    const float2 slub = yarn_slub(yarn, path.key, path.along);
    const float thickness = metal::exp(yarn.unevenness * wander.value.x) * (1.0F + slub.x);
    const float grade = yarn.unevenness * wander.slope.x + slub.y / (1.0F + slub.x);
    const float radius = path.radius * thickness * metal::rsqrt(path.flatness);
    const float squash = path.flatness * metal::rsqrt(thickness);
    const float2 offset = path.offset - float2(0.0F, yarn.wander * yarn.diameter * wander.value.y);
    const float reached = metal::length(offset);
    const float2 inside = offset * metal::min(1.0F / radius, limb / metal::max(reached, FLT_MIN));
    const float dome = metal::sqrt(1.0F - metal::length_squared(inside));
    const float facing = metal::sqrt(1.0F - inside.y * inside.y);

    const float plies = float(metal::clamp(yarn.plies, 1U, uint(material_yarn_plies)));
    const float sector = math_tau / plies;
    const float half_sine = plies > 1.0F ? metal::sin(0.5F * sector) : 0.0F;
    const float2 share = plies > 1.0F ? float2(1.0F, overlap * half_sine) / (1.0F + overlap * half_sine) : float2(0.0F, 1.0F);
    const float start = plies > 1.0F ? math_tau * unit_draws(pcg(uint3(path.key, 2U, 0U))).x : 0.0F;
    const float spun = metal::asin(inside.y) - math_tau * yarn.ply_twist * path.along + start;
    const float ply = metal::round(spun / sector);
    const float turn = spun - sector * ply;
    const float2 lobe = bearing(turn);
    const float chord = metal::sqrt(share.y * share.y - share.x * share.x * lobe.y * lobe.y);
    const float outline = metal::mix(share.x * lobe.x + chord, 1.0F, yarn.looseness);
    const float groove = (yarn.looseness - 1.0F) * share.x * lobe.y * (share.x * lobe.x + chord) / chord;

    const float girth = 0.5F * yarn.diameter * share.y;
    const float opening = 1.0F + share.x * lobe.x / chord;
    const float2 lay = metal::normalize(float2(1.0F, math_tau * yarn.twist * girth));
    const float2 around(-math_tau * (yarn.twist + opening * yarn.ply_twist), opening / (radius * facing));
    const float across = girth * lay.x * (turn + metal::asin(share.x * lobe.y / share.y) - math_tau * yarn.twist * path.along);
    const float winding = math_tau * (yarn.ply_twist * radius + yarn.twist * girth);
    const float3 tangent = metal::normalize(float3(1.0F, winding * facing, path.climb - winding * inside.y));
    const float2 fall = -inside * outline / dome;
    const float frayed = yarn.looseness * radius;
    const float strand = tuft * yarn.fiber.diameter;
    const float seen = frayed > 0.0F ? fiber_visibility(pixel / strand) : 0.0F;
    const float stray = seen > 0.0F ? seen * gradient_noise(path.key)(float2(across, path.along * aspect) / strand).value / noise_deviation : 0.0F;
    return {path, wander.value,
        path.lift + squash * radius * dome * outline,
        float2(path.climb + squash * (fall.x + radius * (0.5F * dome * outline * grade - math_tau * yarn.ply_twist * facing * groove)), squash * (fall.y + groove)),
        metal::saturate(0.5F + (radius * outline - frayed * (0.5F - 0.5F * stray) - reached) / metal::length(float2(pixel, (1.0F - seen) * frayed))),
        radius,
        float2(across, path.along / lay.x),
        metal::float2x2(girth * lay.x * around, float2(1.0F / lay.x, 0.0F)),
        tangent, facing, pcg(uint3(path.key, as_type<uint>(int(ply - plies * metal::floor(ply / plies))), 3U)).x};
}

template <uint Count, typename Curve>
static inline auto yarn_swept(const material_yarn yarn, const Curve curve, const float2 point, const float2 range, const float length, const float flatness, const uint key, const float pixel) -> Yarn_section {
    constexpr float outside = 64.0F;
    constexpr float steepest = 8.0F;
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
    const float t = fold(Steps<4U>(), coarse, [&](const uint halving, const float middle) {
        const float reach = metal::ldexp(step, -int(halving + 1U));
        const float3 levels(risen(metal::max(middle - reach, range.x)), risen(middle), risen(metal::min(middle + reach, range.y)));
        return metal::clamp(levels.x > levels.y ? middle - reach : levels.z > levels.y ? middle + reach : middle, range.x, range.y);
    });
    const float nudge = 0.1F * step;
    const float4 center = curve(t);
    const float3 way = curve(t + nudge).xyz - curve(t - nudge).xyz;
    const float run = metal::length(way.xy);
    const float2 heading = run > FLT_MIN ? way.xy / run : float2(1.0F, 0.0F);
    return yarn_section(yarn, {length * t, (point - center.xy) * rotation(heading), heading, center.z, metal::clamp(way.z / metal::max(run, FLT_MIN), -steepest, steepest), flatness, center.w, 1.0F, key}, pixel);
}

// --- [FIBERS]

static inline auto fiber_bundles(const material_fiber fiber, const Yarn_section section, const float pixel) -> Fiber_bundle {
    constexpr float stretch = 24.0F;
    constexpr float growth = 4.0F;
    const float squeezed = pixel * metal::length(section.rates[0]);
    const uint octaves = uint(metal::clamp(metal::ceil(metal::log2(2.0F * section.path.radius / fiber.diameter) / metal::log2(growth)), 1.0F, 4.0F));
    return fold(Steps<4U>(octaves), Fiber_bundle{}, [&](const uint octave, const Fiber_bundle held) {
        const float width = fiber.diameter * metal::powr(growth, float(octave + 1U));
        const auto drawn = [&]() -> Fiber_bundle {
            const float lean = fiber.disorder * ((octave & 1U) == 0U ? 0.7F : -0.5F);
            const float2 across = section.rates[0] + lean * section.rates[1];
            const Dual<2> noise = gradient_noise(section.key + octave)(float2((section.place.x + lean * section.place.y) / width, section.place.y / (stretch * width)), squeezed / width);
            return {held.rise + fiber.relief * width * noise.value, held.slope + fiber.relief * (noise.slope.x * across + noise.slope.y / stretch * section.rates[1]), held.tone + noise.value, 0.0F};
        };
        return squeezed < 2.0F * width ? drawn() : held;
    });
}

static inline auto fiber_seen(const material_fiber fiber, const Yarn_section section) -> Fiber_bundle {
    constexpr float aspect = 60.0F;
    constexpr float sway_reach = 1.5F;
    return fold(Steps<2U>(), Fiber_bundle{}, [&](const uint layer, const Fiber_bundle held) {
        const float length = aspect * fiber.diameter;
        const Undulation sway = undulation(section.key + layer, section.place.y / length);
        const float lean = fiber.disorder * (layer == 0U ? 1.0F : -0.6F);
        const float place = (section.place.x + lean * section.place.y) / fiber.diameter + sway_reach * fiber.disorder * sway.value.x;
        const float whole = metal::floor(place);
        const float t = 2.0F * (place - whole) - 1.0F;
        const float4 draw = unit_draws(pcg(uint4(section.key, as_type<uint>(int(whole)), layer, 5U)));
        const float dome = metal::sqrt(metal::max(1.0F - t * t, 0.04F));
        const float rise = fiber.diameter * (0.5F * dome + draw.x);
        return rise > held.rise ? Fiber_bundle{rise, -t / dome * (section.rates[0] + (lean + sway_reach * fiber.disorder * fiber.diameter * sway.slope.x / length) * section.rates[1]), 2.0F * draw.y - 1.0F, draw.z} : held;
    });
}

static inline auto yarn_shaded(const material_yarn yarn, const Yarn_section section, const float3 dyed, const float pixel) -> Cloth_sample {
    constexpr float clumping = 0.35F;
    constexpr float crowded = 0.2F;
    constexpr float parted = 0.5F;
    const material_fiber fiber = yarn.fiber;
    const float finest = fiber_visibility(1.5F * pixel * metal::length(section.rates[0]) / fiber.diameter);
    const Fiber_bundle fine = finest > 0.0F ? fiber_seen(fiber, section) : Fiber_bundle{};
    const Fiber_bundle bundles = fiber_bundles(fiber, section, pixel);

    const float share = yarn.blend.a;
    const float gathered = share > 0.0F ? metal::mix(share, metal::smoothstep(-0.12F, 0.12F, bundles.tone + noise_deviation * normal_quantile(metal::min(share, 1.0F - FLT_EPSILON))), clumping) : 0.0F;
    const float crest = section.path.crest * section.facing * section.facing;
    const float rubbed = metal::saturate(yarn.core.a * crest * metal::exp(0.5F * section.wander.w + bundles.tone));
    const float mixed = metal::mix(gathered, float(fine.rank < gathered), finest);
    const float worn = metal::mix(rubbed, float(1.0F - fine.rank < rubbed), finest);
    const float tone = metal::exp(yarn.shade * section.wander.z + fiber.mottle * (bundles.tone / noise_deviation + finest * fine.tone));
    const float3 color = metal::mix(metal::mix(dyed, yarn.blend.rgb, mixed), yarn.core.rgb, worn) * tone;

    const metal::float2x2 frame = rotation(section.path.heading);
    const float3 normal = metal::normalize(float3(-(frame * (section.slope + bundles.slope + finest * fine.slope)), 1.0F));
    return Cloth_sample::lying(fiber, color, float3(frame * section.tangent.xy, section.tangent.z), float4(normal, section.height + bundles.rise + finest * fine.rise), metal::mix(crowded, crowded * parted, finest), section.path.key);
}

static inline auto yarn_averaged(const material_yarn yarn, const float3 dyed, const float2 heading, const float climb, const float compression) -> Cloth_sample {
    constexpr float rounded = 0.8F;
    constexpr float crowded = 0.2F;
    constexpr float crowned = 0.5F;
    const float3 color = metal::mix(metal::mix(dyed, yarn.blend.rgb, yarn.blend.a), yarn.core.rgb, crowned * metal::saturate(yarn.core.a));
    return Cloth_sample::lying(yarn.fiber, color, metal::normalize(float3(heading, climb)), float4(0.0F, 0.0F, 1.0F, 0.0F), crowded + rounded * (1.0F - compression), 0U);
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

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_fiber material_fiber_cotton = {.diameter = 0.0000179F, .roughness = 0.3F, .ior = 1.549F, .passing = 0.1F, .disorder = 0.16F, .mottle = 0.06F, .relief = 0.16F};
PRESET material_fiber material_fiber_flax = {.diameter = 0.000018F, .roughness = 0.54F, .ior = 1.551F, .passing = 0.1F, .disorder = 0.08F, .mottle = 0.07F, .relief = 0.12F};
PRESET material_fiber material_fiber_jute = {.diameter = 0.000045F, .roughness = 0.5F, .ior = 1.55F, .passing = 0.06F, .disorder = 0.24F, .mottle = 0.2F, .relief = 0.3F};
PRESET material_fiber material_fiber_wool = {.diameter = 0.000025F, .roughness = 0.2F, .ior = 1.55F, .passing = 0.08F, .disorder = 0.32F, .mottle = 0.14F, .relief = 0.25F};
PRESET material_fiber material_fiber_silk = {.diameter = 0.0000121F, .roughness = 0.11F, .ior = 1.556F, .passing = 0.15F, .disorder = 0.015F, .mottle = 0.03F, .relief = 0.05F};
PRESET material_fiber material_fiber_polyester = {.diameter = 0.0000125F, .roughness = 0.22F, .ior = 1.593F, .passing = 0.2F, .disorder = 0.03F, .mottle = 0.03F, .relief = 0.06F};
PRESET material_fiber material_fiber_pile = {.diameter = 0.0000185F, .roughness = 0.14F, .ior = 1.593F, .disorder = 0.12F, .mottle = 0.08F, .relief = 0.12F};
PRESET material_fiber material_fiber_carbon = {.diameter = 0.000007F, .roughness = 0.2F, .ior = 2.3F, .disorder = 0.012F, .mottle = 0.03F, .relief = 0.05F};

PRESET material_hairs material_hairs_lint = {
    .strands = {.length = 0.005F, .length_spread = 1.2F, .width = 0.00002F, .width_spread = 0.5F, .depth = 0.00001F, .curvature_spread = 900.0F, .orientation_spread = 3.1416F, .density = 0.004F, .density_spread = 2.5F, .taper = 0.3F, .seed = 9U},
    .color = {0.7F, 0.69F, 0.66F, 0.8F},
    .lift = 0.0004F,
    .fuzz = 0.04F,
    .lie = 0.6F
};

PRESET material_hairs material_hairs_cotton = {
    .strands = {.length = 0.0016F, .length_spread = 1.2F, .width = 0.000018F, .width_spread = 0.5F, .depth = 0.000009F, .curvature_spread = 1800.0F, .orientation_spread = 3.1416F, .density = 0.012F, .density_spread = 2.5F, .taper = 0.3F, .seed = 9U},
    .color = {0.6F, 0.6F, 0.58F, 0.18F},
    .lift = 0.0003F,
    .fuzz = 0.12F,
    .lie = 0.5F
};

PRESET material_hairs material_hairs_wool = {
    .strands = {.length = 0.0026F, .length_spread = 1.2F, .width = 0.000025F, .width_spread = 0.5F, .depth = 0.0000125F, .curvature_spread = 1500.0F, .orientation_spread = 3.1416F, .density = 0.05F, .density_spread = 2.5F, .taper = 0.3F, .seed = 9U},
    .color = {0.6F, 0.57F, 0.52F, 0.15F},
    .lift = 0.0008F,
    .fuzz = 0.32F,
    .lie = 0.4F
};

PRESET material_hairs material_hairs_jute = {
    .strands = {.length = 0.0035F, .length_spread = 1.2F, .width = 0.000035F, .width_spread = 0.5F, .depth = 0.0000175F, .curvature_spread = 900.0F, .orientation_spread = 3.1416F, .density = 0.045F, .density_spread = 2.5F, .taper = 0.3F, .seed = 9U},
    .color = {0.68F, 0.54F, 0.35F, 0.4F},
    .lift = 0.0006F,
    .fuzz = 0.12F,
    .lie = 0.5F
};
PRESET material_yarn material_yarn_jute = {.color = {0.5F, 0.31F, 0.14F, 1.0F}, .blend = {0.6F, 0.42F, 0.22F, 0.35F}, .fiber = material_fiber_jute, .diameter = 0.00088F, .reach = 0.02F, .shade = 0.05F, .wander = 0.06F, .twist = 150.0F, .unevenness = 0.2F, .slubs = 2.0F, .looseness = 0.35F, .slub_length = 0.012F, .slub_swell = 0.3F};
PRESET material_yarn material_yarn_linen = {.color = {0.25F, 0.4F, 0.68F, 1.0F}, .fiber = material_fiber_flax, .diameter = 0.00031F, .reach = 0.015F, .shade = 0.05F, .wander = 0.06F, .twist = 560.0F, .unevenness = 0.2F, .slubs = 5.0F, .looseness = 0.28F, .slub_length = 0.012F, .slub_swell = 0.8F};
PRESET material_yarn material_yarn_tweed = {.color = {0.62F, 0.59F, 0.52F, 1.0F}, .blend = {0.35F, 0.25F, 0.2F, 0.06F}, .fiber = material_fiber_wool, .diameter = 0.00082F, .plies = 2U, .ply_twist = -120.0F, .reach = 0.012F, .shade = 0.05F, .wander = 0.06F, .twist = 180.0F, .unevenness = 0.16F, .looseness = 0.6F};
PRESET material_yarn material_yarn_worsted = {.color = {0.3F, 0.012F, 0.015F, 1.0F}, .fiber = material_fiber_wool, .diameter = 0.00041F, .plies = 2U, .ply_twist = -300.0F, .reach = 0.012F, .shade = 0.05F, .wander = 0.06F, .twist = 440.0F, .unevenness = 0.1F, .looseness = 0.4F};
PRESET material_yarn material_yarn_cable_cotton = {.color = {0.7F, 0.66F, 0.57F, 1.0F}, .fiber = material_fiber_cotton, .diameter = 0.00042F, .plies = 2U, .ply_twist = -370.0F, .reach = 0.012F, .shade = 0.03F, .wander = 0.06F, .twist = 550.0F, .unevenness = 0.08F, .looseness = 0.22F};
PRESET material_yarn material_yarn_aran = {.color = {0.62F, 0.57F, 0.47F, 1.0F}, .fiber = material_fiber_wool, .diameter = 0.0021F, .plies = 4U, .ply_twist = -90.0F, .reach = 0.03F, .shade = 0.05F, .wander = 0.06F, .twist = 135.0F, .unevenness = 0.07F, .looseness = 0.3F};
