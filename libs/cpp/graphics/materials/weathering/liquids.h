#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/materials/structure/solids.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

enum { material_condensation_grades = 10 };

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/coverage.h"
#endif

typedef enum __attribute__((enum_extensibility(closed))) material_liquid_constituent : uint32_t {
    material_liquid_constituent_liquid = material_solid_constituent_count,
    material_liquid_constituent_foam
} material_liquid_constituent;

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_foam {
    packed_float3 color COLOR("Color of a dry raft of bubbles, linear Rec.709");
    float returned PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light that raft turns back");
    float amount PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the liquid a raft covers at its edge, 0 for none");
    float parting PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Deviation of the logarithm of that share between places") USUAL(0.0F, 1.5F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Depth of liquid by which rafts have parted, 0 keeping them everywhere alike");
    float raft PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Size of a raft") USUAL(0.02F, 1.0F);
    float hole PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Size of the largest hole in the lace a raft breaks into") USUAL(0.005F, 0.1F);
    float bubble PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Diameter of the largest bubbles") USUAL(0.0005F, 0.01F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of a bubble's skin with the finer bubbles on it");
    uint32_t seed MEANING("Draw of the rafts");
#ifdef __METAL_VERSION__
    auto operator()(const Surface_state wet, const Dual<2> depth) const -> Surface_state;
#endif
} material_foam;

typedef struct ROLE(wear, 1.0F) material_liquid {
    material_constituent body;
    material_foam foam;
    float level PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Height the liquid stands at over the same zero as the ground, adding to what flowed there");
    float film PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Film left on ground above that level") USUAL(0.0F, 0.0002F);
    material_roughness waves MEANING("Waves on it where it stands deep enough, none for a still one");
    float contact PARAMETER(parameter_unit_radian, 0.0F, 1.57F, "Angle its edge meets the ground at");
    float capillary PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height surface tension lifts its edge over, 0.0027 for water");
    float rise PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Height above the level that pores draw it to") USUAL(0.0F, 0.1F);
    float porosity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the ground's volume that is open to the liquid, where the ground itself states less");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of its face");
    uint32_t seed MEANING("Draw of the waves");
    STAGE
} material_liquid;

typedef struct ROLE(wear, 0.1F) material_condensation {
    float largest PARAMETER(parameter_unit_meter, 0.00001F, 0.05F, "Diameter of the largest drops. On an upright face one runs past about 3 mm on treated glass and 5 mm on clean")
        USUAL(0.001F, 0.008F);
    uint32_t grades PARAMETER(parameter_unit_one, 1, material_condensation_grades, "Halvings from the largest drops to the finest");
    float coverage PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the free face drops of one size cover, those that touch running together and each size filling the gaps larger ones left")
        USUAL(0.2F, 0.6F);
    float contact PARAMETER(parameter_unit_radian, 0.05F, 1.5F, "Angle a drop meets the face at, small on a clean one") USUAL(0.5F, 1.4F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far a drop strays from round, the length of the longest over its breadth less one") USUAL(0.0F, 0.4F);
    float ior PARAMETER(parameter_unit_one, 1.0F, 2.0F, "Index of refraction of the liquid, 1.333 for water");
    float runs PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between drops that ran down the face, 0 for none");
    float run_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of those places where one ran");
    float run_length PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Longest run");
    float regrowth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Size drops grew to again in the way of one that ran, over the largest, 0 for a bare way") USUAL(0.0F, 0.5F);
    float tail PARAMETER(parameter_unit_one, 1.0F, 10.0F, "Length of the half a running drop trails over the half it leads with") USUAL(1.0F, 3.0F);
    float meander PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Steepest slope of a run against the way it fell") USUAL(0.0F, 0.4F);
    packed_float3 lime COLOR("Color of what the drops leave, linear Rec.709");
    float dried PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "Share of the time the largest drops take to dry that has passed. A drop dries in the square of its size, so the small ones leave their rings first");
    float tide PARAMETER(parameter_unit_meter, 0.000001F, 0.01F, "Height of a drop below which its lime settled") USUAL(0.00002F, 0.0005F);
    float crust PARAMETER(parameter_unit_meter, 0.0F, 0.0005F, "Thickness of that ring") USUAL(0.000001F, 0.00003F);
    uint32_t seed MEANING("Draw of the drops");
    STAGE
} material_condensation;

#ifdef __METAL_VERSION__

#include "fronts.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto clouded(const material_constituent solved, const float depth) -> float {
    return metal::dot(safe_div(solved.matter().sheet(depth).reflected, float3(solved.color)), float3(1.0F / 3.0F));
}

static inline auto submerged(const metal_surface_properties bed, const material_constituent liquid, const float roughness, const float depth) -> metal_surface_properties {
    const material_constituent body = liquid.solved();
    const float index = refractive_index(body.ior, body.dispersion)({float4(photopic_wavelength), 0.0F}).x;
    const auto beheld = [&](const metal_surface_properties below, const float3 passed) { return overlaid(below, passed, index, roughness, depth); };
    return phase_mixed(beheld(bed, body.transmitted(2.0F * depth).rgb), beheld(dielectric_surface(float3(body.color), 1.0F), float3(1.0F)), clouded(body, depth));
}

inline auto material_foam::operator()(const Surface_state wet, const Dual<2> depth) const -> Surface_state {
    constexpr float ripened_area = 2.0F / 3.0F;
    const auto floating = [&] {
        const Dual<2> dense = min(max(amount * uneven(wet.site, raft, parting, branch(seed, 1U)) * exp(depth * -safe_div(1.0F, reach)), FLT_EPSILON), 1.0F);
        const auto torn = [](const Dual<2> wall, const Boolean_element<2> place) { return wall * (1.0F - shape_coverage(length(place.local) - metal::sqrt(1.0F - place.draw.x * place.draw.x))); };
        const auto laced = [&] {
            return boolean_fold<2>(Boolean_model{.share = -metal::log(dense.value) / ripened_area, .size = hole},
                wet.site,
                branch(seed, 2U),
                Dual<2>(1.0F),
                torn,
                [&](const Dual<2> wall, const Dual<2> drawn_wall, const Boolean_level sieve) { return wall * mix(dense, drawn_wall, sieve.seen); });
        };
        const Dual<2> lace = hole > 0.0F ? laced() : dense;
        const float packed = -metal::log(1.0F - 0.5F * M_PI_F * metal::rsqrt(3.0F));
        const auto domed = [](const Dual<2> over, const Boolean_element<2> place) {
            const Dual<2> inside = 1.0F - length_squared(place.local);
            return inside.value > 0.0F ? max(over, sqrt(inside) * place.radius) : over;
        };
        const Dual<2> domes = boolean_fold<2>(Boolean_model{.share = packed * float(bubble > 0.0F), .size = bubble, .least = 0.0F},
            wet.site,
            branch(seed, 3U),
            Dual<2>(0.0F),
            domed,
            [](const Dual<2> over, const Dual<2> drawn_domes, const Boolean_level sieve) { return over + drawn_domes * sieve.seen; });
        const Surface_state covered = wet.replaced(dielectric_surface(float3(color), roughness), lace * returned, material_liquid_constituent_foam);
        return covered.with<&Surface_state::coat>(covered.coat + domes * lace);
    };
    return amount > 0.0F && depth.value > 0.0F ? floating() : wet;
}

inline auto material_liquid::operator()(const Surface_state held) const -> Surface_state {
    constexpr float shallows = 0.23F;
    const Dual<2> water = held.surroundings.water;
    const Dual<2> above = held.coat - level;
    const Dual<2> ground = select(above, min(above, 0.0F) - water, water.value > 0.0F);
    const auto wetted_edge = [&] {
        const Dual<2> steepness = length(slope_field(held.site, ground));
        const float2 angle = bearing(0.5F * (metal::atan(steepness.value) - contact));
        const float rate = 1.0F / (1.0F + steepness.value * steepness.value);
        const Dual<2> lifted = steepness.mapped(2.0F * capillary * angle.y, capillary * angle.x * rate, -capillary * rate * rate * (2.0F * steepness.value * angle.x + 0.5F * angle.y));
        const Dual<2> span = steepness * capillary;
        return ground.value >= lifted.value ? lifted : span.value > 0.0F ? exp((ground - lifted) / span) * lifted : Dual<2>();
    };
    const Dual<2> meniscus = capillary > 0.0F ? wetted_edge() : Dual<2>();
    const Dual<2> standing = meniscus - ground;
    const Dual<2> swell = waves(held.site, seed) * saturate(standing * safe_div(shallows, waves.amplitude));
    const Dual<2> depth = max(standing + swell, film);
    const bool flooded = standing.value > film;
    const Dual<2> damp = flooded || rise <= 0.0F ? Dual<2>(float(flooded)) : 1.0F - smootherstep(saturate(ground / rise));
    const auto imbibed = [&] {
        return held.with<&Surface_state::pores, &Surface_state::moisture, &Surface_state::moisture_ior>(
            max(held.pores, porosity), max(held.moisture.field(), damp), damp.value > held.moisture.value ? body.index() : held.moisture_ior);
    };
    const Surface_state soaked = damp.value > 0.0F ? imbibed() : held;
    const auto poured = [&] {
        const auto liquid = submerged(soaked.surface, body, roughness, depth.value);
        const Dual<2> still = water.value > 0.0F ? max(held.coat, level) + water : Dual<2>(level);
        const Dual<2> top = max(still + meniscus + swell, held.coat + film);
        const float cover = metal::max(float(film > 0.0F), shape_coverage(-depth).value);
        const Surface_state wet = soaked.with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::coat, &Surface_state::pores>(phase_mixed(soaked.surface, liquid, cover),
            flooded ? uint(material_liquid_constituent_liquid) : held.constituent,
            top,
            soaked.pores * (1.0F - cover * clouded(body.solved(), depth.value)));
        return foam(wet, standing);
    };
    return depth.value > 0.0F ? poured() : soaked;
}

[[gnu::always_inline]] inline auto material_condensation::operator()(const Surface_state held) const -> Surface_state {
    struct Drops {
        Dual<2> rise MEANING("Water standing over the face");
        Dual<2> water MEANING("Share of the face under it");
        Dual<2> ring MEANING("Share under the lime of what dried");
        Dual<2> clear MEANING("Meters to the border of the nearest drop, below 0 inside") = INFINITY;
        float open MEANING("Share of the face that drops too small to draw leave between them") = 1.0F;
        float hidden = 0.0F;

        auto beside(const Drops next) const -> Drops { return {max(rise, next.rise), water + next.water, ring + next.ring, min(clear, next.clear), open * next.open, hidden + next.hidden}; }
    };

    struct Runs {
        Drops head;
        Dual<2> way MEANING("Meters to the border of the way they cleared") = INFINITY;
    };

    struct Joined_drops {
        Dual<2> pull MEANING("Union of the pulls of drops of one size, which joins those that touch");
        Dual<2> weighed MEANING("Their radii weighed by it");
        Dual<2> clear = INFINITY;
        Boolean_level sieve;
    };

    constexpr float margin = 1.15F;
    constexpr float strewn = 0.75F;
    const Surface_location at = held.site;
    const float widest = 0.5F * largest;
    const float cap = 1.0F / metal::tan(contact);
    const auto left = [&](const float base) { return metal::saturate(1.0F - dried * (widest / base) * (widest / base)); };
    const auto limed = [&](const float base) { return (1.0F - left(base)) * metal::min(base / widest, 1.0F); };
    const auto resting = [&](const Dual<2> square, const Dual<2> base) {
        const Dual<2> inside = max(1.0F - square, 0.0F);
        const Dual<2> full = inside * base / (sqrt(inside + cap * cap) + cap);
        const Dual<2> area = shape_coverage(sqrt(square) - 1.0F);
        const float standing = left(base.value);
        return Drops{.rise = full * standing, .water = area * float(standing > 0.0F), .ring = exp(full * (-1.0F / tide)) * area * limed(base.value)};
    };
    const float2 gravity = (surface_axes(at) * float3(held.surroundings.facing.xy, 0.0F)).xy;
    const float share = run_share * metal::length(gravity);
    const auto trailed = [&] {
        const auto lanes = repeating(metal::float2x2(float2(2.0F * run_length, 0.0F), float2(0.0F, runs)), held.period, metal::precise::atan2(gravity.y, gravity.x));
        const auto place = lanes.inverse * Dual_vector<2, 2>{{{plane_axis(at, float2(1.0F, 0.0F)), plane_axis(at, float2(0.0F, 1.0F))}}};
        const float span = metal::length(lanes.cell[0]);
        const float2 heading = lanes.cell[0] / span;
        const float pitch = wedge(heading, lanes.cell[1]);
        const float lean = metal::dot(heading, lanes.cell[1]);
        const float longest = metal::max(metal::min(run_length, span - widest * (1.0F + tail)), 0.0F);
        const float bend = 0.5F * runs;
        return fold(Steps<3U>(), Runs{}, [&](const uint index, const Runs over) {
            const int2 cell = int2(metal::floor(place.value())) + int2(0, int(index) - 1);
            const uint4 words = hashed(int4(lanes.wrapped(cell), 0, 5), seed);
            const float4 draw = unit_draws(words);
            const float trail = longest * draw.z;
            const Dual<2> aside = place[1] - float(cell.y) - draw.x;
            const Dual<2> down = (place[0] - float(cell.x)) * span + aside * lean;
            const Dual<2> stray = gradient_noise(branch(seed, 2U))(Place<2, 2>{{{{down * (1.0F / bend), float(words.x % 4096U) + 0.5F}}}, metal::float2x2(0.0F), int2(0), 0U, 0U});
            const Dual<2> across = aside * pitch - stray * (meander * bend);
            const Dual<2> beyond = down - metal::mix(trail + widest * tail, metal::max(span - widest, trail + widest * tail), draw.y);
            const Dual<2> behind = beyond * (beyond.value < 0.0F ? 1.0F / tail : 1.0F);
            const auto ran = [&] {
                const Dual<2> square = length_squared(Dual_vector<2, 2>{{{across, behind}}} * (1.0F / widest));
                return Runs{over.head.beside(with<&Drops::clear>(resting(square, widest), (sqrt(square) - 1.0F) * widest)), min(over.way, max(abs(across) - widest, max(beyond, -beyond - trail)))};
            };
            return draw.w < share ? ran() : over;
        });
    };
    const Runs ran = metal::min3(runs, run_length, share) > 0.0F ? trailed() : Runs{};

    const metal::float2x2 pixels = inverted(metal::float2x2(at.dx.xy, at.dy.xy));
    const float steepness = -metal::log(metal::cos(contact)) * (1.0F + cap * cap) - 0.5F;
    const Drops wet = fold(Steps<material_condensation_grades>(coverage > 0.0F ? grades : 0U), ran.head, [&](const uint grade, const Drops over) {
        const float size = metal::ldexp(largest * margin, -int(grade));
        const Dual<2> room = size < regrowth * largest * margin ? over.clear : min(over.clear, ran.way);
        const auto grown = [&](const Joined_drops drawn, const Boolean_element<2> place) {
            const float2 middle = pixels * (place.local.value() * place.radius);
            const float radius = metal::min(place.radius, margin * (room.value - metal::dot(room.slope, middle)));
            const auto joined = [&] {
                const auto lying = rotation(math_tau * place.draw.z) * place.local * (place.radius / radius);
                const Dual<2> square = squared(lying[0]) + squared(lying[1] * (1.0F + unevenness * place.draw.y));
                const Dual<2> pulled = squared(max(1.0F - square, 0.0F)) * (1.0F - drawn.pull);
                return with<&Joined_drops::pull, &Joined_drops::weighed, &Joined_drops::clear>(
                    drawn, drawn.pull + pulled, drawn.weighed + pulled * (radius / margin), min(drawn.clear, (sqrt(square) - 1.0F / margin) * radius));
            };
            return radius > 0.0F ? joined() : drawn;
        };
        const Joined_drops drawn = boolean_fold<2>(Boolean_model{.share = coverage * margin * margin, .size = size, .least = 0.5F, .stray = 2.0F, .staggered = true, .scatter = strewn},
            at,
            branch(seed, 3U + grade),
            Joined_drops{},
            grown,
            [](const Joined_drops, const Joined_drops laid, const Boolean_level sieve) { return with<&Joined_drops::sieve>(laid, sieve); });
        const float seen = drawn.sieve.seen;
        const float base = drawn.sieve.radius / margin;
        const float standing = left(base);
        const float covering = coverage * over.open * (1.0F - shape_coverage(room).value);
        const float lost = covering * (1.0F - seen);
        const Drops found = drawn.pull.value > 0.0F ? resting((1.0F - sqrt(drawn.pull)) * (margin * margin), drawn.weighed / drawn.pull) : Drops{};
        return over.beside(
            {found.rise * seen,
                found.water * seen + lost * float(standing > 0.0F),
                found.ring * seen + lost * metal::min(2.0F * tide * cap / base, 1.0F) * limed(base),
                drawn.clear,
                1.0F - coverage * (1.0F - seen),
                covering * drawn.sieve.hidden() * steepness * standing});
    });

    const Dual<2> water = min(wet.water, 1.0F);
    const Dual<2> ring = min(wet.ring, 1.0F);
    const Dual<2> beaded = at.hidden(2.0F * wet.hidden);
    const Surface_state damp = held.with<&Surface_state::surface, &Surface_state::height, &Surface_state::coat, &Surface_state::moisture>(
        phase_mixed(held.surface, overlaid(held.surface, float3(1.0F), ior, 0.0F, wet.rise.value), water.value),
        held.height + beaded,
        held.coat + wet.rise + beaded,
        max(held.moisture.field(), water));
    const auto spotted = [&] {
        return damp.replaced(with<&metal_surface_properties::diffuse_roughness>(dielectric_surface(float3(lime), 1.0F), 1.0F), ring, held.constituent)
            .raised(ring * crust)
            .with<&Surface_state::deposit>(metal::max(held.deposit, ring.value));
    };
    return ring.value > 0.0F ? spotted() : damp;
}

#endif
