#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(pattern) material_whorl {
    packed_float2 center PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Its middle from the origin, on an animal along the body and across it from the spine");
    float reach PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance from its middle over which it turns the fibers") USUAL(0.01F, 0.1F);
    float winding PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Angle the fibers leave its middle at, 0 straight out, 1.57 around it and 3.14 straight in");
} material_whorl;

ROWS(material_whorl);

typedef struct SUBJECT(pattern) material_swaths {
    float width PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Width of the bands a cleaner, a brush, shears or a hand laid the fibers in, 0 for none") USUAL(0.02F, 0.4F);
    float lean PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Slope each band adds along its run, turned about in the next") USUAL(0.1F, 1.0F);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the bands run in");
#ifdef __METAL_VERSION__
    auto active() const -> bool { return width * lean > 0.0F; }

    auto laid(const float2 point, const float pixel) const -> struct Nap_lie;
#endif
} material_swaths;

typedef struct ROLE(finish, 0.1F) SUBJECT(relief) material_nap {
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the fibers lean toward, on an animal from the way to its tail");
    material_guide turn PARAMETER(parameter_unit_radian,
        -6.2832F,
        6.2832F,
        "Turn out of that direction a hand, a comb or a parting gave the fibers, half a turn where they were stroked against their lie. None where it follows no field");
    float lean PARAMETER(parameter_unit_radian, 0.0F, 1.5F, "Angle of the fibers from upright") USUAL(0.1F, 1.4F);
    float flow PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Size of a place the fibers run alike in") USUAL(0.03F, 0.5F);
    float sway PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Standard deviation of their direction between such places") USUAL(0.0F, 0.6F);
    float turning PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Largest turn of one tuft or lock away from the lie around it") USUAL(0.0F, 0.6F);
    float disorder PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of one tuft's lean, as a slope") USUAL(0.05F, 0.6F);
    float strokes PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Lean that hands and feet left over the surface, as a slope") USUAL(0.0F, 0.8F);
    float stroke_length PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Length of one stroke") USUAL(0.02F, 0.4F);
    float stroke_width PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Width of one stroke") USUAL(0.01F, 0.1F);
    material_swaths swaths;
    material_whorl_rows whorls MEANING("Places the fibers turn about, as at the crown, the shoulder and the flank of an animal");
    float length PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Length of the raised fibers") USUAL(0.0002F, 0.1F);
    float clump PARAMETER(parameter_unit_meter, 0.00001F, 0.1F, "Width of a tuft of fibers that lean together") USUAL(0.0001F, 0.003F);
    float hollow PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light lost between upright fibers, seen from above") USUAL(0.2F, 1.0F);
    float cover PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the surface under raised fibers");
    uint32_t seed SEED("Draw of the strokes and tufts");
#ifdef __METAL_VERSION__
    static constexpr constant float flattest = 1.45F;

    [[gnu::always_inline]] auto closing(const Pattern_period period) const -> material_nap;

    [[gnu::always_inline]] auto wetted(const float wet) const -> material_nap;

    auto lost(const float crossed) const -> float;

    [[gnu::always_inline]] auto lying(const Surface_location at, const struct Nap_ground ground) const -> struct Nap_lie;

    [[gnu::always_inline]] auto tufted(const Surface_location at, const struct Nap_ground ground) const -> struct Nap_tuft;

    [[gnu::always_inline]] auto rooted(const Surface_location at, const struct Nap_ground ground, const uint4 key) const -> float2;

    template <typename Lying>
    [[gnu::always_inline]] auto astray(const struct Nap_lie lie, const struct Nap_ground ground, const float fiber, const Lying lying_at) const -> float;
#endif
    STAGE
} material_nap;

#ifdef __METAL_VERSION__

struct Nap_lie {
    float2 lean MEANING("Slope the fibers lean by, toward their tips");
    metal::float2x2 change MEANING("Change of that slope over a meter to the right and down") = metal::float2x2(0.0F);

    auto upright() const -> Dual<2> {
        const float stand = metal::rsqrt(1.0F + metal::length_squared(lean));
        return {stand, -stand * stand * stand * (lean * change)};
    }

    auto leaning() const -> float2 { return lean * upright().value; }

    auto turned(const Dual<2> angle) const -> Nap_lie {
        const metal::float2x2 turn = rotation(angle.value);
        const float2 swung = turn * lean;
        return {swung, turn * change + Dual<2>::outer(float2(-swung.y, swung.x), angle.slope)};
    }

    auto about(const material_whorl whorl, const float2 place, const float width) const -> Nap_lie {
        const metal::float2x2 even(1.0F);
        const float steep = metal::length(lean);
        const float2 offset = place - float2(whorl.center);
        const float distance = metal::length(offset);
        const auto swirled = [&]() -> Nap_lie {
            const float2 out = safe_div(offset, float2(distance));
            const metal::float2x2 wound = rotation(whorl.winding) * steep;
            const float2 round = wound * out;
            const Dual<2> kept = smoothstep(0.5F * whorl.reach, whorl.reach, Dual<2>(distance, out));
            const float2 met = metal::mix(round, lean, kept.value);
            const float2 way = safe_normalize(met);
            const metal::float2x2 rate =
                wound * (even - Dual<2>::outer(out, out)) * ((1.0F - kept.value) / metal::max3(distance, width, FLT_MIN)) + change * kept.value + Dual<2>::outer(lean - round, kept.slope);
            return {way * steep, (even - Dual<2>::outer(way, way)) * rate * safe_div(steep, metal::length(met))};
        };
        return distance < whorl.reach ? swirled() : *this;
    }

    [[gnu::always_inline]] auto combed(const metal_surface_properties surface, const Surface_location at) const -> metal_surface_properties {
        const metal::float3x3 axes = surface_axes(at);
        const float3 tip(leaning(), 0.0F);
        return with<&metal_surface_properties::fuzz_lean>(surface, float2(metal::dot(axes[0], tip), metal::dot(axes[1], tip)));
    }

    friend auto operator+(const Nap_lie a, const Nap_lie b) -> Nap_lie { return {a.lean + b.lean, a.change + b.change}; }
};

struct Nap_ground {
    float2 place MEANING("Meters along and across what the fibers stand on, by which their lie is counted");
    metal::float2x2 sides MEANING("Sides of the tile the lie closes on, counted the same way, 0 for open ones") = metal::float2x2(0.0F);
    metal::float2x2 axes MEANING("Directions of those two ways in the plane of the surface") = metal::float2x2(1.0F);
    float turn MEANING("Radians the form of the body turns the lie by there") = 0.0F;

    [[gnu::always_inline]] static auto flat(const Surface_location at) -> Nap_ground { return {at.point.xy, metal::float2x2(at.sides[0].xy, at.sides[1].xy)}; }

    auto mapped(const Nap_lie lie) const -> Nap_lie {
        const float2 laid = axes * lie.lean;
        return {laid * safe_div(metal::length(lie.lean), metal::length(laid), 1.0F), axes * lie.change * metal::transpose(axes)};
    }
};

struct Nap_tuft {
    Nap_lie lie;
    Dual<2> rise;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LIE]

inline auto material_swaths::laid(const float2 point, const float pixel) const -> Nap_lie {
    constexpr float border = 0.15F;
    const float2 way = bearing(direction);
    const float2 side(-way.y, way.x);
    const float phase = metal::dot(point, side) / width;
    const float swing = metal::sinpi(phase);
    const float size = metal::rsqrt(swing * swing + border * border);
    const float strength = lean * frequency_clamp(pixel / width) * metal::sqrt(1.0F + border * border);
    const float turning = strength * M_PI_F * metal::cospi(phase) * border * border * size * size * size / width;
    return {way * (strength * swing * size), Dual<2>::outer(way * turning, side)};
}

MEANING("The same nap with its bands as wide as a tile takes them") inline auto material_nap::closing(const Pattern_period period) const -> material_nap {
    const auto fitted = [&]() -> material_swaths {
        const Repeating_lattice tile = repeating(metal::float2x2(float2(2.0F * swaths.width, 0.0F), float2(0.0F)), period, swaths.direction + M_PI_2_F);
        const float2 across = metal::transpose(tile.stated)[0];
        return with<&material_swaths::width, &material_swaths::direction>(swaths, swaths.width / metal::length(across), metal::precise::atan2(across.y, across.x) - M_PI_2_F);
    };
    return with<&material_nap::swaths>(*this, swaths.active() && metal::any(period.length > 0.0F) ? fitted() : swaths);
}

inline auto material_nap::wetted(const float wet) const -> material_nap {
    constexpr float sodden = 1.4F;
    return with<&material_nap::lean>(*this, metal::mix(lean, metal::max(lean, sodden), wet));
}

inline auto material_nap::lying(const Surface_location at, const Nap_ground ground) const -> Nap_lie {
    constexpr float steepest = 3.0F;
    constexpr float fan = 0.9F;
    const float width = at.footprint();
    const float steep = metal::tan(metal::min(lean, flattest));
    const auto swayed = [&]() -> Dual<2> { return sway * gradient_noise(branch(seed, 3U)).repeating(ground.sides, float2(flow))(ground.place, width); };
    const auto drawn = [&]() -> Dual<2> { return turn(at).pulled_back(inverted(metal::float2x2(at.dx.xy, at.dy.xy)) * ground.axes); };
    const Dual<2> angle = (flow * sway > 0.0F ? swayed() : Dual<2>()) + (turn.stated() ? drawn() : Dual<2>());
    const Nap_lie whorled = fold(Steps<field_rows_limit>(whorls.count), Nap_lie{bearing(direction + ground.turn) * steep}.turned(angle), [&](const uint index, const Nap_lie held) {
        return held.about(whorls.first[index], ground.place, width);
    });
    const auto stroked = [&](const uint layer) -> Nap_lie {
        const auto axes = rotation(direction + fan * (float(layer) - 0.5F));
        const Dual<2> mark = perlin_noise(branch(seed, layer)).repeating(metal::transpose(axes) * ground.sides, float2(stroke_length, stroke_width))(ground.place * axes, width);
        const float2 part = smooth_step(-0.3F, 0.3F).shape.integral(mark.value).zw;
        const float2 along = axes[0] * strokes;
        return {along * (part.x - 0.5F), Dual<2>::outer(along * part.y, axes * mark.slope)};
    };
    const Nap_lie marked = strokes * stroke_length * stroke_width > 0.0F ? whorled + stroked(0U) + stroked(1U) : whorled;
    const Nap_lie laid = swaths.active() ? marked + swaths.laid(ground.place, width) : marked;
    const float magnitude = metal::length(laid.lean);
    const float most = metal::max(steepest, steep);
    const auto pressed = [&]() -> Nap_lie {
        const float2 axis = laid.lean / magnitude;
        return {axis * most, (metal::float2x2(1.0F) - Dual<2>::outer(axis, axis)) * laid.change * (most / magnitude)};
    };
    return ground.mapped(magnitude > most ? pressed() : laid);
}

inline auto material_nap::tufted(const Surface_location at, const Nap_ground ground) const -> Nap_tuft {
    const Nap_lie swept = lying(at, ground);
    const auto gathered = [&]() -> Nap_tuft {
        const Dual<2> tuft = perlin_noise(branch(seed, 2U)).repeating(ground.sides, float2(clump))(ground.place, at.footprint());
        const float strayed = disorder * clump;
        return {swept + ground.mapped({strayed * tuft.slope, strayed * tuft.curvature}), tuft.pulled_back(metal::transpose(ground.axes))};
    };
    return clump > 0.0F ? gathered() : Nap_tuft{swept, 0.0F};
}

MEANING("Lean of one tuft at its root, with its own turn") inline auto material_nap::rooted(const Surface_location at, const Nap_ground ground, const uint4 key) const -> float2 {
    const float drawn = turning > 0.0F ? turning * (2.0F * unit_draws(pcg(key + 1U)).x - 1.0F) : 0.0F;
    return rotation(drawn) * (disorder * clump > 0.0F ? tufted(at, ground).lie : lying(at, ground)).lean;
}

MEANING("Most a tuft whose fibers reach here leans away from the lie here, as a slope. The lie is asked a step in meters away") template <typename Lying>
inline auto material_nap::astray(const Nap_lie lie, const Nap_ground ground, const float fiber, const Lying lying_at) const -> float {
    const float2 step = fiber * lie.leaning();
    const float steep = metal::length(lie.lean);
    const float beside = metal::max(metal::distance(lie.lean, lying_at(-step).lean), metal::distance(lie.lean, lying_at(step).lean));
    const float near = metal::length(step);
    const bool swirled = fold(Steps<field_rows_limit>(whorls.count), false, [&](const uint index, const bool held) {
        const material_whorl own = whorls.first[index];
        return held || metal::distance(ground.place, float2(own.center)) < own.reach + near;
    });
    return metal::min((swirled ? 2.0F * steep : beside) + turning * steep, 2.0F * (steep + strokes + swaths.lean));
}

// --- [SHADE]

MEANING("Share of the open sky a fiber loses to those it lies under, by how many a level ray crosses above it") inline auto material_nap::lost(const float crossed) const -> float {
    constexpr float bend = 0.79666F;
    constexpr float middle = 0.92402F;
    const float depth = metal::max(crossed, 0.0F);
    const float sky = metal::fma(bend, depth, 1.0F) / (1.0F + depth * (bend + M_PI_2_F + depth * (middle + 0.5F * bend * depth)));
    return hollow * (1.0F - sky);
}

inline auto material_nap::operator()(const Surface_state held) const -> Surface_state {
    const auto raised = [&] {
        const Surface_location at = held.stock;
        const Nap_tuft tuft = closing(held.period).tufted(at, Nap_ground::flat(at));
        const Dual<2> stand = tuft.lie.upright();
        const float shaded = 1.0F - cover * hollow * stand.value * stand.value;
        const auto matted = [&](const float smooth) { return metal::mix(smooth, 1.0F, cover); };
        const auto beneath = held.surface;
        const auto surface = with<&metal_surface_properties::roughness, &metal_surface_properties::diffuse_roughness, &metal_surface_properties::fuzz, &metal_surface_properties::fuzz_roughness>(
            beneath, matted(beneath.roughness), matted(beneath.diffuse_roughness), float4(metal::sqrt(beneath.base.rgb), cover), metal::mix(0.8F, 0.25F, stand.value));
        const Dual<2> rise = (cover * length * stand * (1.0F + tuft.rise * 0.5F)).pulled_back(metal::float2x2(at.dx.xy, at.dy.xy));
        return held.raised(rise).with<&Surface_state::surface, &Surface_state::local_visibility>(tuft.lie.combed(surface, at), held.local_visibility * shaded);
    };
    return cover > 0.0F ? raised() : held;
}

#endif
