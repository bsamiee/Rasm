#pragma once

#include "frame.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#else
#include <stddef.h>
#include <stdint.h>

#include "graphics/scheduling/plan.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_film_burn_cells = 128, imaging_film_burn_planes = 2 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_film_burn_role : uint32_t {
    imaging_film_burn_role_picture MEANING("Linear light of a picture that never was film, premultiplied. Its empty places are clear film"),
    imaging_film_burn_role_dyes MEANING("Dye density of the strip, neutral density in the fourth lane. With no table it is density in red, green and blue"),
    imaging_film_burn_role_table MEANING("Response, curves and dyes of the process"),
    imaging_film_burn_role_transmitted
    MEANING("Light the film lets through, 1 for no film, with the share of film in alpha. Another picture shows through the hole where its light is laid under by that share")
} imaging_film_burn_role;

typedef struct SUBJECT(age) Imaging_film_burn_lamp {
    packed_float2 center PARAMETER(parameter_unit_micrometer, -1.0e+5F, 1.0e+5F, "Hottest place of the lamp from the middle of the frame");
    float beam PARAMETER(parameter_unit_micrometer, 100.0F, 1.0e+5F, "Deviation of the lamp's spot on the film") USUAL(500.0F, 1.0e+4F);
    float pace PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Speed of the burn against the clock") USUAL(0.25F, 8.0F);
    float heating PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Heat the lamp gives black film at its hottest place each second, 1 being the heat that opens the base") USUAL(0.05F, 1.0F);
    float cooling PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Share of its heat the film loses to the air each second") USUAL(0.05F, 0.5F);
    float spreading PARAMETER(parameter_unit_micrometer, 0.0F, 1.0e+4F, "Distance heat travels through the film in a second") USUAL(100.0F, 600.0F);
    float soaking PARAMETER(parameter_unit_one, 0.005F, 1.0F, "Heat that staying warm for 2.7 times as long makes up for") USUAL(0.02F, 0.12F);
    float absorption PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the heat that follows the picture. At 1 clear film takes none, at 0 clear and black film take alike");
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Standard deviation of the heat from place to place, as film lies against the gate in some places and off it in others")
        USUAL(0.0F, 0.25F);
    float unevenness_size PARAMETER(parameter_unit_micrometer, 10.0F, 1.0e+5F, "Size of those places");
} Imaging_film_burn_lamp;

typedef struct SUBJECT(age) Imaging_film_burn_dyes {
    packed_float3 failing PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Heat at which half of the cyan, magenta and yellow dye is gone");
    packed_float3 residue PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of each dye that no heat takes");
    float crusting PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Deviation of that heat from crust to crust") USUAL(0.0F, 0.5F);
    packed_float3 browning PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Density of browned gelatin in red, green and blue");
    packed_float2 cooking PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Heat at which gelatin starts to brown, in full at twice that, and heat at which it leaves as smoke and browns no more");
    float browning_rate PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Share of the raw gelatin that browns each second between the two") USUAL(0.1F, 3.0F);
    float streaks PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Standard deviation of the brown in streaks that run toward the hottest place") USUAL(0.0F, 0.6F);
} Imaging_film_burn_dyes;

typedef struct SUBJECT(pattern) Imaging_film_burn_blisters {
    float boiling PARAMETER(parameter_unit_one, 0.01F, 2.0F, "Heat at which the first blisters rise");
    float bursting PARAMETER(parameter_unit_one, 0.01F, 2.0F, "Heat at which the last wall between two blisters has broken");
    float size PARAMETER(parameter_unit_micrometer, 1.0F, 5000.0F, "Median diameter of the largest blisters") USUAL(30.0F, 400.0F);
    float size_spread PARAMETER(parameter_unit_one, 0.0F, 1.5F, "Deviation of the logarithm of that diameter") USUAL(0.0F, 0.7F);
    float fineness PARAMETER(parameter_unit_one, 0.25F, 1.0F, "Size of each finer generation of blisters against the one before");
    float crowding PARAMETER(parameter_unit_one, 0.1F, 1.0F, "Diameter of a blister against the distance between them");
    float stretch PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Share by which blisters lengthen toward the hottest place as the film melts") USUAL(0.0F, 1.0F);
    float scattering PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Density of a steep blister wall, which throws light past the lens");
    float thickness PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Density of the picture at which its emulsion is thick enough for round blisters. Clearer places crumble into a net") USUAL(0.0F, 1.5F);
    float crumbling PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Density of that net") USUAL(0.0F, 1.0F);
} Imaging_film_burn_blisters;

typedef struct SUBJECT(age) Imaging_film_burn_emulsion {
    float loosening PARAMETER(parameter_unit_one, 0.01F, 2.0F, "Heat at which the emulsion comes off the base inside a thin dark line, where blisters crowd and their walls thicken");
    float melting PARAMETER(parameter_unit_one, 0.01F, 2.0F, "Heat at which the emulsion melts and its blisters press against each other");
    float clearing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the melted emulsion that runs off and leaves clear base");
    float charring PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Share of the melted emulsion that chars each second it stays hot") USUAL(0.0F, 3.0F);
    float opacity PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Optical density of the charred emulsion");
    packed_float3 soot PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Color of what blocks the light, as density in red, green and blue for a density of 1");
    float thinning PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its density the emulsion loses where a blister stretches it");
    float ridge PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Density of the line around the loose emulsion");
    float scorch PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Density the film takes just before it melts");
    float grain PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Density of the grain a softened emulsion shows");
} Imaging_film_burn_emulsion;

typedef struct SUBJECT(age) Imaging_film_burn_support {
    float softening PARAMETER(parameter_unit_one, 0.01F, 2.0F, "Heat at which the film softens and buckles. It leaves focus there, and has settled back by the heat of the first blisters");
    float swelling PARAMETER(parameter_unit_micrometer, 0.0F, 5000.0F, "Height the softened film swells out of focus") USUAL(0.0F, 500.0F);
    float defocus PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Blur for each um out of focus, the reciprocal of the f-number");
    float buckling PARAMETER(parameter_unit_micrometer, 0.0F, 5000.0F, "Distance the buckled film shifts the picture") USUAL(0.0F, 200.0F);
    float crease PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Density of the wrinkles that cross softened film");
    float crease_width PARAMETER(parameter_unit_micrometer, 1.0F, 1000.0F, "Width of a wrinkle");
    float shards PARAMETER(parameter_unit_micrometer, 10.0F, 1.0e+5F, "Size of the pieces the base tears in");
    float facets PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the hole's outline that follows those pieces and not the heat");
    float tearing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Heat past which film beside a hole tears away with it, which sets how far the hole snaps open");
    float retreat PARAMETER(parameter_unit_micrometer, 0.0F, 1.0e+5F, "Distance the edge of the hole draws back each second through that film") USUAL(100.0F, 5000.0F);
    float roll PARAMETER(parameter_unit_micrometer, 0.1F, 5000.0F, "Width of the rolled edge around the hole");
    float bead PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Density of that edge");
    float lip PARAMETER(parameter_unit_micrometer, 0.1F, 5000.0F, "Reach of the thin film that hangs inside the hole");
} Imaging_film_burn_support;

typedef struct Imaging_film_burn {
    Imaging_film_burn_lamp lamp;
    Imaging_film_burn_dyes dyes;
    Imaging_film_burn_blisters blisters;
    Imaging_film_burn_emulsion emulsion;
    Imaging_film_burn_support support;
} Imaging_film_burn;

typedef struct SUBJECT(age) Imaging_film_burning {
    double seconds PARAMETER(parameter_unit_second, 0.0F, 1.0e+5F, "Time of the shot at which the picture is seen");
    double before PARAMETER(
        parameter_unit_second, 0.0F, 1.0e+5F, "Time of the shot in the picture drawn before this one, whose burn goes on here. A time after this one makes the burn from its start");
    Imaging_film_burn burn;
    imaging_film_stop stop;
    Film_frame frame;
    int32_t stopped MEANING("Number of the frame that stood still, which the burn travels with once the film runs on");
} Imaging_film_burning;

typedef struct Imaging_film_burn_pass {
    Imaging_film_burn burn;
    Film_frame frame;
    int32_t stopped MEANING("Number of the frame that stood still, which the burn travels with once the film runs on");
    uint32_t step MEANING("Number of the step of heat, which turns its samples against those of the step before");
    float duration MEANING("Seconds of the burn that the step takes");
    float crawled MEANING("Micrometers the strip has crept on under the lamp, above 0 toward the next frame");
    uint32_t pictured MEANING("1 where a picture that never was film stands in place of the dyes");

#ifdef __METAL_VERSION__
    auto field() const -> uint;
    auto crept() const -> float2;
#endif
} Imaging_film_burn_pass;

static_assert(sizeof(Imaging_film_burn_lamp) == 44U && sizeof(Imaging_film_burn_dyes) == 56U && sizeof(Imaging_film_burn_blisters) == 40U);
static_assert(sizeof(Imaging_film_burn_emulsion) == 48U && sizeof(Imaging_film_burn_support) == 52U && sizeof(Imaging_film_burn) == 240U && alignof(Imaging_film_burn) == 4U);
static_assert(sizeof(Imaging_film_burn_pass) == 304U && alignof(Imaging_film_burn_pass) == 4U);

#ifdef __METAL_VERSION__

constexpr constant float burn_unopened = 4.0F * float(imaging_film_burn_cells);

struct Burnt_film {
    float heat;
    float cooked;
    float gelatin;
    float edge;

    static auto of(const float4 held) -> Burnt_film { return {held.x, held.y, held.z, held.w}; }

    auto stored() const -> float4 { return {heat, cooked, gelatin, edge}; }

    auto browned() const -> float { return metal::saturate(gelatin); }

    auto charred() const -> float { return metal::saturate(gelatin - 1.0F); }
};

struct Burn_grid {
    float side;

    static auto of(const Film_frame frame) -> Burn_grid {
        constexpr float margin = 1.25F;
        return {margin * metal::max(frame.gauge.picture[0], frame.gauge.picture[1])};
    }

    auto pitch() const -> float { return side / float(imaging_film_burn_cells); }

    auto point(const float2 cell) const -> float2 { return cell * pitch() - 0.5F * side; }

    auto cell(const float2 point) const -> float2 { return (point + 0.5F * side) / pitch(); }

    auto holds(const float2 point) const -> bool { return metal::all(metal::abs(point) < 0.5F * side); }

    auto pixels(const Film_frame frame) const -> float { return pitch() / frame.pixel; }
};

struct Burn_state {
    metal::texture2d<float, metal::access::sample> held;

    auto operator()(const float2 cell, const uint plane = 0U) const -> float4 {
        constexpr metal::sampler linear(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_edge);
        const float2 inside = metal::clamp(cell, 0.5F, float(imaging_film_burn_cells) - 0.5F);
        return held.sample(linear, inside + float2(0.0F, float(plane * uint(imaging_film_burn_cells))));
    }

    auto smooth(const float2 cell) const -> float4 {
        return cubic_bspline_taps([&](const float2 at, const float weight) { return weight * (*this)(at); }, cell - 0.5F, bool2(true));
    }

    auto rise(const float2 cell) const -> metal::float2x4 {
        const float2 half_cell(0.5F, 0.0F);
        return {smooth(cell + half_cell) - smooth(cell - half_cell), smooth(cell + half_cell.yx) - smooth(cell - half_cell.yx)};
    }
};

struct Blister {
    float2 apart;
    float radius;
    float power;
    float cooked;
    float bond;
};

struct Blister_layer {
    float covered;
    float walls;
    float cores;
    float2 lift;
};

struct Hole {
    float edge;
    float share;
    float skin;
};

#endif

// --- [VALUES] --------------------------------------------------------------------------

PRESET Imaging_film_burn imaging_film_burn_stuck_frame = {
    .lamp =
        {.center = {900.0F, 500.0F},
            .beam = 1000.0F,
            .pace = 1.0F,
            .heating = 0.22F,
            .cooling = 0.12F,
            .spreading = 220.0F,
            .soaking = 0.05F,
            .absorption = 0.7F,
            .unevenness = 0.06F,
            .unevenness_size = 1200.0F},
    .dyes = {.failing = {0.26F, 0.76F, 1.05F}, .residue = {0.0F, 0.12F, 0.3F}, .crusting = 0.35F, .browning = {0.0F, 0.34F, 1.5F}, .cooking = {0.2F, 9.0F}, .browning_rate = 0.35F, .streaks = 0.1F},
    .blisters =
        {.boiling = 0.4F, .bursting = 0.98F, .size = 125.0F, .size_spread = 0.32F, .fineness = 0.5F, .crowding = 0.66F, .stretch = 0.6F, .scattering = 1.9F, .thickness = 0.9F, .crumbling = 0.55F},
    .emulsion =
        {.loosening = 0.72F, .melting = 0.84F, .clearing = 0.0F, .charring = 0.3F, .opacity = 2.4F, .soot = {0.75F, 1.7F, 2.2F}, .thinning = 0.35F, .ridge = 0.9F, .scorch = 0.12F, .grain = 0.25F},
    .support = {
        .softening = 0.3F,
        .swelling = 900.0F,
        .defocus = 0.3F,
        .buckling = 22.0F,
        .crease = 0.75F,
        .crease_width = 11.0F,
        .shards = 620.0F,
        .facets = 0.45F,
        .tearing = 0.96F,
        .retreat = 2200.0F,
        .roll = 45.0F,
        .bead = 0.9F,
        .lip = 90.0F
    }
};

PRESET Imaging_film_burn imaging_film_burn_cleared_emulsion = {
    .lamp =
        {.center = {0.0F, -1500.0F},
            .beam = 1500.0F,
            .pace = 1.0F,
            .heating = 0.42F,
            .cooling = 0.3F,
            .spreading = 330.0F,
            .soaking = 0.05F,
            .absorption = 0.9F,
            .unevenness = 0.06F,
            .unevenness_size = 700.0F},
    .dyes = {.failing = {0.27F, 0.38F, 0.14F}, .residue = {0.0F, 0.0F, 0.0F}, .crusting = 0.2F, .browning = {0.03F, 0.24F, 1.0F}, .cooking = {0.1F, 0.32F}, .browning_rate = 1.0F, .streaks = 0.35F},
    .blisters =
        {.boiling = 0.2F, .bursting = 0.6F, .size = 75.0F, .size_spread = 0.35F, .fineness = 0.55F, .crowding = 0.75F, .stretch = 0.2F, .scattering = 1.1F, .thickness = 0.25F, .crumbling = 0.2F},
    .emulsion =
        {.loosening = 0.31F, .melting = 0.33F, .clearing = 1.0F, .charring = 0.0F, .opacity = 1.2F, .soot = {1.0F, 1.15F, 1.3F}, .thinning = 0.85F, .ridge = 1.1F, .scorch = 0.3F, .grain = 0.35F},
    .support = {
        .softening = 0.3F,
        .swelling = 200.0F,
        .defocus = 0.3F,
        .buckling = 25.0F,
        .crease = 0.2F,
        .crease_width = 9.0F,
        .shards = 600.0F,
        .facets = 0.3F,
        .tearing = 0.95F,
        .retreat = 2200.0F,
        .roll = 35.0F,
        .bead = 0.7F,
        .lip = 60.0F
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wold-style-cast"

MEANING("Burn of a picture that fills a frame of the gauge, from its start. before goes on from a picture drawn earlier") static inline Imaging_film_burning imaging_film_burning_shown(
    const Imaging_film_burn burn, const imaging_film_stop stop, const Film_gauge gauge, const uint32_t width, const uint32_t height, const double seconds) {
    const Imaging_film_burning shown = {
        .seconds = seconds,
        .before = 0.0,
        .burn = burn,
        .stop = stop,
        .frame = film_frame_shown(gauge, width, height, seconds - imaging_film_stood(stop, seconds)),
        .stopped = film_frame_index(gauge, (double)stop.start)
    };
    return shown;
}

#pragma clang diagnostic pop

[[gnu::nothrow]] MEANING("Passes that burn a frame of film, or a picture as though it were one") size_t imaging_film_burn_plan(
    const Imaging_film_burning* burning, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

#else

inline auto Imaging_film_burn_pass::field() const -> uint {
    constexpr uint stream = 0x6275726EU;
    return branch(frame.draws(stream), uint(stopped));
}

inline auto Imaging_film_burn_pass::crept() const -> float2 { return metal::transpose(rotation(frame.gauge.travel)) * float2(0.0F, crawled); }

static inline auto neutral_density(const float4 dye) -> float { return metal::dot(dye.xyz, float3(1.0F / 3.0F)) + dye.w; }

// --- [CHEMISTRY]

[[gnu::always_inline]] static inline auto dyes_left(const Imaging_film_burn burn, const float cooked) -> float3 {
    constexpr float spent = 8.0F;
    const float3 failing = float3(burn.dyes.failing) / burn.lamp.soaking;
    const float3 dose = metal::exp(metal::min(cooked / burn.lamp.soaking - failing, spent)) - metal::exp(-failing);
    return metal::mix(float3(burn.dyes.residue), float3(1.0F), metal::exp2(-metal::max(dose, 0.0F)));
}

[[gnu::always_inline]] static inline auto melted_share(const Imaging_film_burn burn, const float cooked) -> float {
    return metal::smoothstep(burn.emulsion.melting, burn.emulsion.melting + burn.lamp.soaking, cooked);
}

template <typename Show>
[[gnu::always_inline]] static inline auto light_through(const Show show, const float4 dye, const float3 left, const float kept, const float3 stain) -> float3 {
    return show(kept * float4(left * dye.xyz, dye.w)) * metal::exp10(-stain);
}

[[gnu::always_inline]] static inline auto cooked_gelatin(const Imaging_film_burn burn, const Burnt_film before, const float cooked, const float heat, const float duration) -> float {
    constexpr float leaving = 0.75F;
    const auto running = [&](const float at) { return burn.emulsion.clearing * melted_share(burn, at); };
    const float2 limits(burn.dyes.cooking);
    const float browns = smootherstep(limits.x, 2.0F * limits.x, heat) * (1.0F - smootherstep(leaving * limits.y, limits.y, heat));
    const float chars = melted_share(burn, cooked) * metal::smoothstep(0.5F * burn.emulsion.melting, burn.emulsion.melting, heat);
    const float left = before.gelatin * safe_div(1.0F - running(cooked), 1.0F - running(before.cooked), 1.0F);
    const float raw = 1.0F - metal::saturate(left);
    const float brown = left > 1.0F ? left : 1.0F - raw * metal::exp(-burn.dyes.browning_rate * duration * browns);
    return 2.0F - (2.0F - brown) * metal::exp(-burn.emulsion.charring * duration * chars);
}

// --- [HEAT]

template <typename Show>
[[gnu::always_inline]] static inline auto heated(const Imaging_film_burn_pass pass, const uint2 cell, const Burn_state state, const Show show) -> Burnt_film {
    constexpr float coldest = 1e-6F;
    constexpr uint searched = 25U;
    constexpr float most = 40.0F;
    const Imaging_film_burn burn = pass.burn;
    const Burn_grid grid = Burn_grid::of(pass.frame);
    const float pitch = grid.pitch();
    const float2 place = shading::sample_position(cell);
    const float2 at = grid.point(place);
    const Burnt_film before = Burnt_film::of(state(place));
    const uint field = pass.field();
    const auto around = [](const uint index) { return float2(float(index % 3U), float(index / 3U)) - 1.0F; };

    const float reach = burn.lamp.spreading / pitch;
    const float variance = reach * reach * pass.duration;
    const float stride = metal::max(metal::sqrt(3.0F * variance), 1.0F);
    const bool wide = stride > 1.0F;
    const float outer = variance / (2.0F * (stride * stride + (wide ? 1.0F / 6.0F : 0.0F)));
    const auto turn = stride * rotation(wide ? math_golden_angle * float(pass.step) : 0.0F);
    const float conducted = fold(Steps<9U>(), 0.0F, [&](const uint index, const float sum) {
        const float2 offset = around(index);
        const float2 weight = metal::select(float2(outer), float2(1.0F - 2.0F * outer), offset == 0.0F);
        return sum + weight.x * weight.y * state(place + turn * offset).x;
    });

    struct Neighbors {
        float nearest;
        float hottest;
        float2 rise;
    };

    const Neighbors near = fold(Steps<9U>(), Neighbors{before.edge, before.heat, float2(0.0F)}, [&](const uint index, const Neighbors held) {
        const float2 offset = around(index);
        const Burnt_film beside = Burnt_film::of(state(place + offset));
        return Neighbors{metal::min(held.nearest, beside.edge + metal::length(offset)), metal::max(held.hottest, beside.heat), held.rise + offset * beside.heat / 6.0F};
    });

    const float dark = burn.emulsion.clearing * melted_share(burn, before.cooked);
    const float3 stain = float3(burn.dyes.browning) * before.browned() + float3(burn.emulsion.soot) * (burn.emulsion.opacity * before.charred() * (1.0F - dark));
    const float passed = metal::dot(metal::saturate(light_through(show, state(place + pass.crept() / pitch, 1U), dyes_left(burn, before.cooked), 1.0F - dark, stain)), float3(1.0F / 3.0F));
    const auto drawn = [&](const float finer, const uint stream) { return gradient_noise(finer * at / burn.lamp.unevenness_size, branch(field, stream)); };
    const float strays = (drawn(1.0F, 0U) + 0.5F * drawn(2.3F, 1U)) / metal::sqrt(1.25F);
    const float uneven = metal::max(1.0F + burn.lamp.unevenness * strays, 0.0F);
    const float2 apart = (at - float2(burn.lamp.center)) / burn.lamp.beam;
    const float film = metal::saturate(0.5F + before.edge);
    const float taken = burn.lamp.heating * metal::exp(-0.5F * metal::length_squared(apart)) * (1.0F - burn.lamp.absorption * passed) * uneven * film;

    const float lost = burn.lamp.cooling * pass.duration;
    const float heat = conducted * metal::exp(-lost) + taken * pass.duration * exprel(-lost);
    const float middle = 0.5F * (conducted + heat);
    const float soaking = burn.lamp.soaking;
    const float dose = metal::exp(metal::min((middle - before.cooked) / soaking, most)) - metal::exp(-before.cooked / soaking);
    const float cooked = before.cooked + soaking * metal::log(1.0F + metal::max(burn.lamp.heating * pass.duration / soaking * dose, 0.0F));

    const auto hole_beside = [&] {
        return fold(Steps<searched * searched>(), near.nearest, [&](const uint index, const float nearest) {
            const float2 offset = float2(float(index % searched), float(index / searched)) - float(searched / 2U);
            return metal::min(nearest, state(place + offset).w + metal::length(offset));
        });
    };
    const float beside = middle > 0.5F * burn.support.tearing ? hole_beside() : near.nearest;
    const float drawn_back = burn.support.retreat * pass.duration / pitch * smootherstep(burn.support.tearing, burn.support.tearing + burn.lamp.soaking, middle);
    const float nearest = beside < float(imaging_film_burn_cells) ? beside - drawn_back : burn_unopened;
    const float torn = metal::max(heat, near.hottest) >= 1.0F ? metal::clamp((1.0F - heat) / metal::max(metal::length(near.rise), coldest), -1.0F, 1.0F) : burn_unopened;
    return {heat, cooked, cooked_gelatin(burn, before, cooked, middle, pass.duration), metal::max(metal::min(nearest, torn), -burn_unopened)};
}

template <typename Dyes>
[[gnu::always_inline]] static inline auto averaged_dyes(const Imaging_film_burn_pass pass, const uint2 cell, const Dyes dyes) -> float4 {
    constexpr uint most = 16U;
    const Burn_grid grid = Burn_grid::of(pass.frame);
    const float width = grid.pixels(pass.frame);
    const float2 middle = pass.frame.texel(grid.point(shading::sample_position(cell)));
    const uint across = metal::max(Steps<most>(metal::ceil(0.5F * width)).count, 1U);
    return fold(Steps<most * most>(across * across), float4(0.0F), [&](const uint index, const float4 sum) {
        const float2 share = (float2(uint2(index % across, index / across)) + 0.5F) / float(across) - 0.5F;
        return sum + dyes(middle + width * share);
    }) / float(across * across);
}

// --- [BLISTERS]

template <typename Cooked, typename Thick>
[[gnu::always_inline]] static inline auto blistered(const Imaging_film_burn burn, const uint field, const float2 at, const float2 rise, const float window, const Cooked cooked, const Thick thick)
    -> Blister_layer {
    constexpr uint scales = 3U;
    constexpr uint across = 4U;
    constexpr uint near = across * across;
    constexpr float widest = 1.5F;
    const Imaging_film_burn_blisters blisters = burn.blisters;
    const float melting = burn.emulsion.melting;
    const float level = cooked(at);
    const auto loosened = [&](const float felt) { return smootherstep(burn.emulsion.loosening, burn.emulsion.loosening + burn.lamp.soaking, felt); };
    const float loose = loosened(level);
    const float lengthened = blisters.stretch * smootherstep(metal::mix(blisters.boiling, melting, 0.6F), melting + burn.lamp.soaking, level);
    const float2 pull = safe_normalize(rise) * metal::sqrt(lengthened / (1.0F + lengthened));
    return fold(Steps<scales>(), Blister_layer{0.0F, 0.0F, 0.0F, float2(0.0F)}, [&](const uint scale, const Blister_layer held) {
        const float size = blisters.size * metal::powr(blisters.fineness, float(scale));
        const float pitch = size / blisters.crowding;
        const float bound = 1.4F * pitch * (1.0F - metal::length_squared(pull));
        const float begins = metal::mix(blisters.boiling, melting, 0.15F * float(scales - 1U - scale));
        const float full = 0.6F * metal::max(melting - begins, burn.lamp.soaking);
        const float resolved = metal::smoothstep(1.0F, 3.0F, size / window);
        const int2 first = int2(metal::floor(at / pitch - 0.5F)) - 1;
        const bool rises = resolved > 0.0F && level + 2.5F * pitch * metal::length(rise) > begins;
        metal::array<Blister, near> sites{};
        each(Steps<near>(rises ? near : 0U), [&](const uint index) {
            const int2 cell = first + int2(uint2(index % across, index / across));
            const float4 draw = unit_draws(int4(cell, int(scale), 0), field);
            const float2 site = (float2(cell) + 0.1F + 0.8F * draw.xy) * pitch;
            const float felt = cooked(site);
            const float grown = metal::saturate((felt - metal::mix(begins, melting, draw.w)) / full);
            const float mature = 0.5F * size * metal::exp(blisters.size_spread * metal::clamp(normal_quantile(draw.z), -widest, widest));
            const float pressed = 0.75F + 0.85F * loosened(felt);
            const float radius = metal::min(mature * metal::sqrt(grown * thick(site)) * pressed, bound);
            const float2 offset = at - site;
            const float2 apart = offset - pull * metal::dot(offset, pull);
            sites[index] = {apart, radius, radius > 0.0F ? metal::length_squared(apart) - radius * radius : INFINITY, felt, metal::fract(61.0F * draw.z + 37.0F * draw.w)};
        });
        const uint owner = fold(Steps<near>(rises ? near : 0U), 0U, [&](const uint index, const uint best) { return sites[index].power < sites[best].power ? index : best; });
        const Blister own = sites[owner];

        struct Outline {
            float depth;
            float wall;
        };

        const Outline outline = fold(Steps<near>(rises && own.radius > 0.0F ? near : 0U), Outline{own.radius - metal::length(own.apart), INFINITY}, [&](const uint index, const Outline sofar) {
            const Blister other = sites[index];
            const auto joined = [&] {
                const float between = metal::max(metal::length(other.apart - own.apart), FLT_MIN);
                const float breaks = metal::mix(melting, blisters.bursting, metal::fract(own.bond + other.bond));
                const float broken = metal::smoothstep(breaks, breaks + 0.5F * burn.lamp.soaking, 0.5F * (own.cooked + other.cooked));
                const float reach = other.radius - metal::length(other.apart) - 2.0F * (1.0F - broken) * (own.radius + other.radius);
                const float fillet = metal::max(0.3F * own.radius * broken, FLT_MIN);
                const float blend = metal::max(fillet - metal::abs(sofar.depth - reach), 0.0F);
                return Outline{metal::max(sofar.depth, reach) + 0.25F * blend * blend / fillet, metal::min(sofar.wall, 0.5F * (other.power - own.power) / between + 4.0F * broken * size)};
            };
            return index != owner && other.radius > 0.0F ? joined() : sofar;
        });
        const float inside = own.radius > 0.0F ? metal::min(outline.depth, outline.wall) : -INFINITY;
        const float share = metal::saturate((level - begins) / (metal::max(melting - begins, 0.0F) + full));
        const float mean = -expm1(-0.25F * M_PI_F * blisters.crowding * blisters.crowding * metal::exp(2.0F * blisters.size_spread * blisters.size_spread) * share * thick(at));
        const float covered = metal::mix(mean, own.radius > 0.0F ? shape_coverage(-inside, window) : 0.0F, resolved) * (1.0F - held.covered);
        const float rim = metal::mix(0.24F, 0.42F, loose) * metal::min(own.radius, 0.6F * size);
        const float steep = metal::mix(0.6F, 1.0F - metal::smoothstep(0.5F * rim - 0.5F * window, rim + 0.5F * window, inside), resolved);
        return Blister_layer{
            held.covered + covered,
            held.walls + covered * steep * metal::mix(0.6F, 1.0F, loose),
            held.cores + covered * (1.0F - steep),
            held.lift + covered * resolved * steep * 0.2F * size * safe_normalize(own.apart)
        };
    });
}

// --- [OPENING]

[[gnu::always_inline]] static inline auto opened(
    const Imaging_film_burn_support support, const uint field, const float2 at, const float smooth, const float window, const Burn_grid grid, const Burn_state state) -> Hole {
    const auto torn = [&] {
        const int2 cell = int2(metal::floor(at / support.shards));
        const float2 pieces = fold(Steps<9U>(support.facets > 0.0F ? 9U : 0U), float2(0.0F, FLT_MIN), [&](const uint index, const float2 held) {
            const int2 beside = cell + int2(uint2(index % 3U, index / 3U)) - 1;
            const float2 site = (float2(beside) + unit_draws(int4(beside, 0, 7), field).xy) * support.shards;
            const float apart = metal::length(at - site);
            const float weight = metal::exp(-24.0F * apart / support.shards);
            return held + weight * float2(metal::min(grid.pitch() * state(grid.cell(site)).w, smooth + apart), 1.0F);
        });
        return metal::mix(smooth, pieces.x / pieces.y, support.facets) + 0.02F * support.shards * perlin_noise(at / (0.2F * support.shards), branch(field, 21U));
    };
    const float edge = smooth < 2.0F * support.shards + support.roll ? torn() : smooth;
    const float hanging = support.lip * (0.1F + 2.6F * metal::max(perlin_noise(0.7F * at / support.shards, branch(field, 15U)), 0.0F));
    return {edge, shape_coverage(edge, window), metal::exp(metal::min(edge, 0.0F) / hanging)};
}

// --- [PICTURE]

template <typename Dyes, typename Show>
[[gnu::always_inline]] static inline auto burned(const Imaging_film_burn_pass pass, const float2 place, const Dyes dyes, const Burn_state state, const Show show) -> float4 {
    constexpr uint taps = 12U;
    const Imaging_film_burn burn = pass.burn;
    const Burn_grid grid = Burn_grid::of(pass.frame);
    const float pixel = pass.frame.pixel;
    const float2 at = metal::transpose(rotation(pass.frame.gauge.travel)) * pass.frame.after(pass.stopped, pass.frame.gate(place));
    const float2 cell = grid.cell(at);
    const Burnt_film film = Burnt_film::of(grid.holds(at) ? state.smooth(cell) : float4(0.0F, 0.0F, 0.0F, burn_unopened));

    const auto shown = [&]() __attribute__((always_inline)) {
        constexpr float flattest = 0.25F;
        const uint field = pass.field();
        const auto noise = [&](const float size, const uint stream) { return pixel < size ? frequency_clamp(pixel / size) * perlin_noise(at / size, branch(field, stream)) : 0.0F; };
        const float level = film.cooked;
        const float size = burn.blisters.size;
        const float shards = burn.support.shards;
        const metal::float2x4 slopes = state.rise(cell);
        const float2 rise = float2(slopes[0].y, slopes[1].y) / grid.pitch();
        const float edge = grid.pitch() * film.edge / metal::max(metal::length(float2(slopes[0].w, slopes[1].w)), flattest);
        const float soft = metal::smoothstep(0.5F * burn.support.softening, 1.5F * burn.support.softening, level);
        const auto buckled = [&](const uint stream) { return noise(0.9F * shards, stream) + 0.45F * noise(0.38F * shards, stream + 2U); };
        const float2 buckle(buckled(16U), buckled(17U));
        const float settled = metal::saturate((level - 0.5F * burn.support.softening) / (burn.blisters.boiling - 0.5F * burn.support.softening));
        const float focus = 4.0F * settled * (1.0F - settled) * burn.support.swelling * burn.support.defocus * (0.8F + 0.4F * noise(3.0F * shards, 20U));
        const float window = pixel + focus;
        const Hole hole = opened(burn.support, field, at, edge, window, grid, state);
        const Blister_layer blisters = blistered(
            burn,
            field,
            at,
            rise,
            window,
            [&](const float2 point) { return state(grid.cell(point)).y; },
            [&](const float2 point) {
                const float formed = metal::saturate(neutral_density(state(grid.cell(point + pass.crept()), 1U)) / metal::max(burn.blisters.thickness, FLT_MIN));
                return formed * formed;
            });

        const float2 moved = place - (burn.support.buckling * soft * buckle + blisters.lift) / pixel;
        const auto unsharp = [&] {
            return fold(Steps<taps>(), float4(0.0F), [&](const uint tap, const float4 sum) { return sum + dyes(moved + 0.5F * focus / pixel * fibonacci_point(tap, taps).disc()); }) / float(taps);
        };
        const float4 dye = focus > 0.5F * pixel ? unsharp() : dyes(moved);

        const float melted = melted_share(burn, level);
        const float cleared = burn.emulsion.clearing * melted;
        const float crust = noise(0.62F * size, 8U) + 0.7F * noise(0.24F * size, 9U) + 0.6F * noise(0.09F * size, 10U);
        const float3 left = dyes_left(burn, level * (1.0F + burn.dyes.crusting * crust));
        const float stretched = 1.0F - burn.emulsion.thinning * blisters.cores;

        const float formed = metal::saturate(neutral_density(dye) / metal::max(burn.blisters.thickness, FLT_MIN));
        const float net = 1.0F - metal::smoothstep(0.0F, 0.25F, metal::abs(noise(0.3F * size, 30U) + 0.5F * noise(0.13F * size, 31U)));
        const float crumbled = burn.blisters.crumbling * net * (1.0F - formed) * smootherstep(burn.blisters.boiling, burn.emulsion.loosening, level);
        const float2 outward = at - float2(burn.lamp.center);
        const float reach = metal::max(metal::length(outward), FLT_MIN);
        const float streak = gradient_noise(float3(burn.lamp.beam / size * outward / reach, reach / (6.0F * size)), branch(field, 32U));
        const float streaked = metal::max(1.0F + burn.dyes.streaks * streak, 0.0F);

        const float line = (level - burn.emulsion.loosening) / metal::max(metal::length(rise), FLT_MIN) / (0.35F * size * (0.6F + metal::saturate(0.5F + noise(1.4F * size, 28U))));
        const float4 fold_line = perlin_noise<float4>(at / (3.5F * shards) + 0.12F * buckle, branch(field, 5U));
        const float across = 3.5F * shards * metal::abs(fold_line.w) / metal::max(metal::length(fold_line.xy), 0.05F) / burn.support.crease_width;
        const float creased = smootherstep(burn.support.softening, burn.blisters.boiling + 0.3F * burn.support.softening, level) * metal::smoothstep(0.0F, 0.15F, noise(2.2F * shards, 6U))
                              * (1.0F - film.charred()) * metal::exp(-across * across);
        const float rolled = metal::saturate(hole.edge / burn.support.roll);
        const float beaded = 2.0F * metal::sqrt(rolled * (1.0F - rolled));

        const float charred = burn.emulsion.opacity * film.charred() * metal::mix(1.0F, film.charred(), blisters.cores);
        const float scorched = burn.emulsion.scorch * smootherstep(burn.blisters.boiling, burn.emulsion.melting, level) * (1.0F - melted);
        const float speckled = burn.emulsion.grain * soft * (noise(0.09F * size, 26U) + 0.8F * noise(0.05F * size, 25U));
        const float blocking = (1.0F - 0.85F * cleared) * (burn.blisters.scattering * blisters.walls + speckled + crumbled) + (1.0F - cleared) * (charred + scorched)
                               + burn.emulsion.ridge * metal::exp(-line * line) + burn.support.crease * creased + burn.support.bead * beaded;
        const float3 stain = float3(burn.dyes.browning) * (film.browned() * streaked * metal::mix(stretched, 1.0F, cleared)) + float3(burn.emulsion.soot) * metal::max(blocking, 0.0F);
        const float3 light = light_through(show, dye, left, stretched * (1.0F - cleared), stain);

        const float3 hanging = metal::exp10(-0.5F * float3(burn.dyes.browning) - 0.08F);
        const float3 through = metal::mix(float3(1.0F), hanging, hole.skin);
        return float4(metal::mix(light, through, hole.share), 1.0F - hole.share * (1.0F - hole.skin));
    };
    return film.cooked > 0.0F || film.edge <= 0.0F ? shown() : float4(show(dyes(place)), 1.0F);
}

#endif
