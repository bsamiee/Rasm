#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"

#ifdef __METAL_VERSION__
#include "../../shading/dual.h"
#include "../../shading/noise.h"
#include "../../shading/surface_location.h"
#include "../stage.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_fold_generations = 3, material_fold_octaves = 12, material_rhythm_doublings = 16 };

#ifdef __METAL_VERSION__
constexpr constant float2 laguerre_nodes = 2.0F + float2(-M_SQRT2_F, M_SQRT2_F);
constexpr constant float2 laguerre_weights = 0.25F * float2(2.0F + M_SQRT2_F, 2.0F - M_SQRT2_F);
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_fold {
    float amplitude PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Rise of a crest above its undisturbed layer") USUAL(0.0F, 0.1F);
    float wavelength PARAMETER(parameter_unit_meter, 0.0001F, 100.0F, "Distance between crests across their hinges") USUAL(0.01F, 1.0F);
    float hinge PARAMETER(parameter_unit_meter, 0.0001F, 100.0F, "Distance a crest runs along its hinge") USUAL(0.05F, 3.0F);
    float persistence PARAMETER(parameter_unit_meter, 0.0001F, 100.0F, "Distance through the layers over which one fold gives way to another") USUAL(0.02F, 1.0F);
    float bearing PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of the hinges about the pole of the layers, crossing generations interfering");
    float vergence PARAMETER(parameter_unit_one, -3.0F, 3.0F, "Sideways lean of a crest over its rise");
    float cuspation PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Domes meeting in cusps at 1, basins meeting in ridges at -1");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Amplitude each halving of the wavelength keeps") USUAL(0.0F, 0.6F);
    float calm PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the block the folds leave undisturbed");
    uint32_t octaves PARAMETER(parameter_unit_one, 0, material_fold_octaves, "Halvings of the wavelength, none leaving the layers flat");
} material_fold;

typedef struct material_variation {
    float contrast PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Coefficient of variation of a constituent's concentration between layers");
    float coherence PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that variation each thicker group takes, layers of a group being alike at 1");
} material_variation;

typedef struct material_rhythm {
    float thickness PARAMETER(parameter_unit_meter, 0.000001F, 10.0F, "Mean thickness of a layer");
    float variation PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Coefficient of variation of the thickness") USUAL(0.3F, 1.0F);
    float correlation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the thickness variation each thicker group takes, neighbors being alike at 1") USUAL(0.1F, 0.5F);
    float extent PARAMETER(parameter_unit_one, 1.0F, 1000.0F, "Distance along a layer over its thickness at which it changes") USUAL(5.0F, 60.0F);
    float pinching PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Greatest change of thickness and concentration along a layer over their deviation between layers, wedging it out") USUAL(0.0F, 1.5F);
    float gradation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the thinner half of a group over which its contact with the other half grades") USUAL(0.0F, 0.4F);
    float fading PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Side a contact grades to: the layer above at 1, sharp at its base, the layer below at -1, both alike at 0");
    uint32_t doublings PARAMETER(parameter_unit_one, 0, material_rhythm_doublings, "Halvings from the thickest group down to a layer");
    uint32_t seed MEANING("Draw of the sequence");
} material_rhythm;

typedef struct material_layering {
    material_fold folds[material_fold_generations];
    material_rhythm beds;
    material_rhythm laminae;
    float inclination PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Angle from the block's depth to the pole of the layers, 0 cutting along them");
    float azimuth PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of the pole across the block's face");
    float curvature PARAMETER(parameter_unit_per_meter, 0.0F, 1000.0F, "Curvature of the first layer about the hinge, 0 growing planes and more growing rings");
    float shear PARAMETER(parameter_unit_one, -10.0F, 10.0F, "Sideways travel over distance through the layers");
    float foreset PARAMETER(parameter_unit_radian, 0.0F, 0.7F, "Steepest dip of laminae inside a bed") USUAL(0.0F, 0.6F);
    float tangency PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Flattening of a dipping lamina toward the base of its bed");
    float wander PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Spread of the dip direction between beds");
    uint32_t seed MEANING("Draw of the block");
#ifdef __METAL_VERSION__
    auto bed(const struct Strata_point at, const struct Layer_grading graded) const -> struct Layer;
    auto operator()(const struct Strata_point at, const struct Layer_grading bedded, const struct Layer_grading laminated) const -> struct Stratigraphy_sample;
#endif
} material_layering;

#ifdef __METAL_VERSION__

struct Layer_grading {
    float4 contrast;
    float4 coherence;

    static auto of(
        const material_variation first = {0.0F, 0.0F}, const material_variation second = {0.0F, 0.0F}, const material_variation third = {0.0F, 0.0F}, const material_variation fourth = {0.0F, 0.0F})
        -> Layer_grading {
        return {float4(first.contrast, second.contrast, third.contrast, fourth.contrast), float4(first.coherence, second.coherence, third.coherence, fourth.coherence)};
    }
};

struct Strata_point {
    Dual<3> along;
    Dual<3> depth;
    Dual<3> strike;
    Dual<3> bulge;
    metal::float2x3 pixel;

    static auto framed(const metal::float3x3 axes, const Surface_location at) -> Strata_point {
        const auto axis = [&](const int index) { return Dual<3>(metal::dot(at.point, axes[index]), axes[index]); };
        return {axis(0), axis(1), axis(2), 0.0F, metal::float2x3(at.dx, at.dy)};
    }

    auto position() const -> float3 { return float3(along.value, depth.value, strike.value); }

    auto place() const -> Place<3, 3, true> { return {{{{along, depth, strike}}}, pixel, int3(0), 0U, 0U}; }

    auto displaced(const float3 travel) const -> Strata_point {
        const auto carried = [&](const Dual<3> axis) { return axis + metal::dot(axis.slope, travel); };
        return {carried(along), carried(depth), carried(strike), carried(bulge), pixel};
    }

    auto turned(const float2 heading) const -> Strata_point { return {along * heading.x + strike * heading.y, depth, strike * heading.x - along * heading.y, bulge, pixel}; }

    auto drift(const float reach, const uint field) const -> Dual<3> {
        const auto wave = gradient_noise(field).scaled(safe_div(1.0F, reach));
        const bool bent = metal::any(bulge.slope != 0.0F);
        return bent ? wave(Place<3, 3, true>{{{{along, strike, bulge}}}, pixel, int3(0), 0U, 0U}) : wave(Place<2, 3, true>{{{{along, strike}}}, pixel, int2(0), 0U, 0U});
    }

    auto blur(const Dual<3> level) const -> float {
        const auto at = place();
        return metal::max(Blur::of(at.across(level), at.uncertainty(level)).width, FLT_MIN);
    }
};

struct Layer_group {
    Dual<3> base;
    Dual<3> roof;
    float4 grade;
    float4 unseen;
    float4 enrichment;
    float unevenness;
    float resolved;
    int index;
    uint key;
};

struct Layer {
    Dual<3> height;
    Dual<3> place;
    Dual<3> contact;
    float3 normal;
    float thickness;
    float resolved;
    float4 grade;
    float4 unseen;
    int nearest;
    int index;
    uint key;
};

struct Stratigraphy_sample {
    Strata_point point;
    Layer bed;
    Layer lamina;
    float4 grade;
    float4 unseen;
};

struct Ply_section {
    uint index = 0U;
    uint neighbor = 0U;
    Dual<2> contact = INFINITY;

    static auto at(const Dual<2> depth, const float face, const float ply, const uint count) -> Ply_section {
        const uint inside = count > 2U ? count - 2U : 0U;
        const float bottom = face + float(inside) * ply;
        const uint index = depth.value < face ? 0U : depth.value >= bottom ? inside + 1U : 1U + uint((depth.value - face) / ply);
        const Dual<2> upper = index > 0U ? depth - (face + float(index - 1U) * ply) : Dual<2>(INFINITY);
        const Dual<2> lower = index <= inside ? face + float(index) * ply - depth : Dual<2>(INFINITY);
        const bool above = upper.value < lower.value;
        return count > 1U ? Ply_section{index, above ? index - 1U : index + 1U, above ? upper : lower} : Ply_section{};
    }

    template <typename Ply, typename Binder>
    auto joined(const float thickness, const Ply ply, const Binder binder) const -> Surface_state {
        const Surface_state face = ply(index);
        const Dual<2> reach = coverage(contact - 0.5F * thickness);
        const auto bonded = [&] {
            const Dual<2> beyond = coverage(contact + 0.5F * thickness);
            const Dual<2> bond = reach - beyond;
            const Surface_state other = beyond.value > 0.0F ? ply(neighbor) : face;
            const Surface_state seam = bond.value > 0.0F ? binder(metal::min(index, neighbor)) : face;
            const auto section = [&](const auto a, const auto b, const auto glue) {
                return a + (b - a) * beyond + (glue - a) * bond;
            };
            const Surface_state sides = face.replaced(other.surface, safe_div(beyond.value, 1.0F - bond.value), other.constituent);
            return sides.replaced(seam.surface, bond, seam.constituent)
                .with<&Surface_state::height, &Surface_state::coat, &Surface_state::pores, &Surface_state::local_visibility, &Surface_state::element>(
                    section(face.height, other.height, seam.height), section(face.coat, other.coat, seam.coat),
                    section(face.pores, other.pores, seam.pores).value, section(face.local_visibility, other.local_visibility, seam.local_visibility).value,
                    bond.value > 0.5F ? seam.element : face.element);
        };
        return reach.value > 0.0F ? bonded() : face;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DEFORMATION]

template <uint Most>
static inline auto octave_weight(const Steps<Most> steps, const float kept) -> float {
    return fold(steps, 0.0F, [&](const uint, const float sum) { return sum * kept + 1.0F; });
}

static inline auto unfolded(const material_fold wave, const Strata_point held, const uint field) -> Strata_point {
    constexpr float lacunarity = 2.0F;
    const Steps<material_fold_octaves> steps(wave.octaves);
    const auto folded = [&] {
        const float2 heading = bearing(wave.bearing);
        const auto place = held.turned(heading).place().scaled(safe_div(float3(1.0F), float3(wave.wavelength, wave.persistence, wave.hinge)));
        const auto crests = gradient_noise(field).then([cuspation = wave.cuspation](const auto level, const auto at) {
            const auto cusped = [&] { return (noise_deviation * metal::sqrt(M_2_PI_F) - at.magnitude(level)) * metal::copysign(metal::rsqrt(1.0F - M_2_PI_F), cuspation); };
            return cuspation != 0.0F ? mix(level, cusped(), metal::abs(cuspation)) : level;
        });
        const Octaves<> octaves{.spectrum = {.detail = float(steps.count) - 1.0F, .roughness = wave.roughness, .lacunarity = lacunarity, .turn = math_golden_angle}};
        const Dual<3> swell = crests.octaves(octaves)(place) * (wave.amplitude * octave_weight(steps, wave.roughness));
        const auto zoned = [&] {
            const float still = noise_deviation * normal_quantile(wave.calm);
            return swell * gradient_noise(field).scaled(1.0F / lacunarity).shaped(smooth_step(still, still + noise_deviation))(place);
        };
        const Dual<3> rise = wave.calm > 0.0F ? zoned() : swell;
        const Dual<3> slip = rise * wave.vergence;
        return Strata_point{held.along + slip * heading.x, held.depth + rise, held.strike + slip * heading.y, held.bulge, held.pixel};
    };
    return steps.count > 0U && wave.amplitude > 0.0F && wave.calm < 1.0F ? folded() : held;
}

static inline auto undeformed(const material_layering layers, const Surface_location at) -> Strata_point {
    const float2 dip = bearing(layers.inclination);
    const float2 facing = bearing(layers.azimuth);
    const float3 pole(dip.y * facing, dip.x);
    const float3 lateral(facing.y, -facing.x, 0.0F);
    return Strata_point::framed(metal::float3x3(lateral, pole, metal::cross(pole, lateral)), at);
}

static inline auto restored(const material_layering layers, const Surface_location at) -> Strata_point {
    const Strata_point block = undeformed(layers, at);
    const Strata_point sheared{block.along - block.depth * layers.shear, block.depth, block.strike, block.bulge, block.pixel};
    const Strata_point flat =
        fold(Steps<material_fold_generations>(), sheared, [&](const uint generation, const Strata_point held) { return unfolded(layers.folds[generation], held, branch(layers.seed, generation)); });
    const auto ringed = [&] {
        const Dual<3> radius = length(flat.along * layers.curvature, flat.depth * layers.curvature + 1.0F);
        const Dual<3> spoke = max(radius, FLT_EPSILON);
        const Dual<3> depth = ((squared(flat.along) + squared(flat.depth)) * layers.curvature + flat.depth * 2.0F) / (radius + 1.0F);
        return Strata_point{flat.along / spoke, depth, flat.strike, (flat.depth - depth) / spoke, flat.pixel};
    };
    return layers.curvature > 0.0F ? ringed() : flat;
}

// --- [DEPOSITION]

template <typename T>
static inline auto log_variance(const T variation) -> T {
    return metal::log(1.0F + variation * variation);
}

static inline auto sample_layer_group(const material_rhythm sequence, const Layer_grading gradings, const Strata_point at, const float depth, const uint field) -> Layer_group {
    const Steps<material_rhythm_doublings> steps(sequence.doublings);
    const auto portioned = [&](const auto left, const auto share, const uint step) { return left * metal::mix(share, decltype(share)(1.0F), float(step == steps.count)); };
    const auto deviation = [](const auto variance) { return metal::sqrt(metal::exp(variance) - 1.0F); };
    const auto standard = [](const auto draw) { return metal::sqrt(3.0F) * (2.0F * draw - 1.0F); };
    const float pixel = at.blur(at.depth);
    const auto shown = [&](const float thickness) { return metal::saturate(thickness / pixel - 1.0F); };

    const float size = (sequence.thickness > 0.0F ? sequence.thickness : 1.0F / FLT_EPSILON) * metal::exp2(float(steps.count));
    const float4 enrichment = log_variance(gradings.contrast);
    const float unevenness = log_variance(sequence.variation);
    const float4 rich = portioned(enrichment, gradings.coherence, 0U);
    const float loose = portioned(unevenness, sequence.correlation, 0U);
    const auto boundary = [&](const float index) { return size * (index + metal::clamp(M_SQRT1_2_F * deviation(loose) * standard(unit_draws(int2(int(index), 0), field).x), -0.5F, 0.5F)); };
    const float nearest = metal::rint(depth / size);
    const float first = nearest - float(depth < boundary(nearest));
    const float whole = shown(2.0F * size);
    const Layer_group group{
        .base = boundary(first),
        .roof = boundary(first + 1.0F),
        .grade = 1.0F + whole * metal::clamp(deviation(rich) * standard(unit_draws(int2(int(first), 1), field)), -1.0F, 1.0F),
        .unseen = enrichment - rich * (whole * whole),
        .enrichment = enrichment - rich,
        .unevenness = unevenness - loose,
        .resolved = whole,
        .index = int(first),
        .key = branch(field, as_type<uint>(int(first)))
    };

    const float wedge = sequence.pinching * noise_deviation;
    const float gain = metal::rsqrt(1.0F + wedge * wedge);
    const auto halved = [&](const uint step, const Layer_group held) {
        const Dual<3> body = held.roof - held.base;
        const float4 mineral = portioned(held.enrichment, gradings.coherence, step + 1U);
        const float spread = portioned(held.unevenness, sequence.correlation, step + 1U);
        const Dual<3> change = sequence.pinching > 0.0F ? at.drift(sequence.extent * size * metal::exp2(-float(step)), held.key) * sequence.pinching : Dual<3>(0.0F);
        const Dual<3> share = saturate((change + standard(unit_draws(uint2(held.key)).x)) * (0.5F * gain * deviation(spread)) + 0.5F);
        const Dual<3> contact = held.base + body * share;
        const float offset = depth - contact.value;
        const bool upper = offset >= 0.0F;
        const float graded = sequence.gradation * metal::min(share.value, 1.0F - share.value) / (1.0F + metal::abs(sequence.fading));
        const float2 ramp = graded * body.value * (sequence.fading + float2(-1.0F, 1.0F));
        const float lower = 1.0F - smootherstep(ramp.x, ramp.y, offset);
        const float4 swing = 2.0F * gain * deviation(mineral) * (standard(unit_draws(int2(0), held.key)) + change.value);
        const float mean = share.value + sequence.fading * graded;
        const float4 enriched = metal::clamp(swing, -1.0F / (1.0F - mean + FLT_EPSILON), 1.0F / (mean + FLT_EPSILON));
        const float resolved = shown(body.value);
        return Layer_group{
            .base = select(held.base, contact, upper),
            .roof = select(contact, held.roof, upper),
            .grade = metal::max(held.grade * (1.0F + resolved * enriched * (lower - mean)), 0.0F),
            .unseen = held.unseen - mineral * (resolved * resolved * (1.0F - gain * gain * change.variance)),
            .enrichment = held.enrichment - mineral,
            .unevenness = held.unevenness - spread,
            .resolved = resolved,
            .index = 2 * held.index + int(upper),
            .key = branch(held.key, uint(upper))
        };
    };
    return fold(steps, group, halved, [](const Layer_group held) { return held.resolved > 0.0F; });
}

static inline auto layer(const material_rhythm sequence, const Layer_grading gradings, const Strata_point at, const uint field) -> Layer {
    const Layer_group own = sample_layer_group(sequence, gradings, at, at.depth.value, field);
    const Dual<3> above = at.depth - own.base;
    const Dual<3> below = own.roof - at.depth;
    const Dual<3> thickness = own.roof - own.base;
    const bool upper = below.value < above.value;
    const Dual<3> margin = select(above, below, upper);
    const float unit = safe_div(1.0F, metal::length(margin.slope), 1.0F);
    const float inside = metal::saturate(0.5F + margin.value / at.blur(margin));
    const auto beyond = [&] { return sample_layer_group(sequence, gradings, at, at.depth.value + (upper ? 2.0F : -2.0F) * margin.value, field).grade; };
    return {
        .height = above,
        .place = above / max(thickness, FLT_EPSILON),
        .contact = margin * unit,
        .normal = (upper ? -unit : unit) * margin.slope,
        .thickness = own.resolved > 0.0F ? thickness.value * unit : sequence.thickness,
        .resolved = own.resolved,
        .grade = inside < 1.0F ? metal::mix(beyond(), own.grade, inside) : own.grade,
        .unseen = own.unseen,
        .nearest = own.index + int(upper),
        .index = own.index,
        .key = own.key
    };
}

static inline auto dipping(const material_layering layers, const Strata_point at, const Layer bed) -> Strata_point {
    const float4 draw = unit_draws(int2(0), bed.key);
    const float2 dip = bearing(layers.foreset * draw.y);
    const Strata_point run = at.turned(bearing(layers.wander * (2.0F * draw.x - 1.0F)));
    const Dual<3> rise = bed.height * powr(max(bed.place, FLT_EPSILON), -layers.tangency) / (1.0F - layers.tangency);
    return {run.along * dip.x + rise * dip.y, rise * dip.x - run.along * dip.y, run.strike, run.bulge, run.pixel};
}

inline auto material_layering::bed(const Strata_point at, const Layer_grading graded) const -> Layer { return layer(beds, graded, at, branch(seed, beds.seed)); }

inline auto material_layering::operator()(const Strata_point at, const Layer_grading bedded, const Layer_grading laminated) const -> Stratigraphy_sample {
    const Layer bed = this->bed(at, bedded);
    const bool dipped = foreset > 0.0F && beds.thickness > 0.0F;
    const Layer lamina = layer(laminae, laminated, dipped ? dipping(*this, at, bed) : at, branch(dipped ? bed.key : branch(seed, beds.seed), laminae.seed));
    const float seen = dipped ? metal::saturate(2.0F * bed.contact.value / at.blur(bed.contact)) : 1.0F;
    return {at, bed, lamina, bed.grade * metal::mix(float4(1.0F), lamina.grade, seen), bed.unseen + metal::mix(log_variance(laminated.contrast), lamina.unseen, seen * seen)};
}

#endif
