#pragma once

#include "emulsions.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum film_mark_code : uint32_t { film_mark_code_stroke, film_mark_code_particle, film_mark_code_fiber, film_mark_code_mold, film_mark_code_water } film_mark_code;

typedef enum film_place_code : uint32_t { film_place_code_strip, film_place_code_gate, film_place_code_frame } film_place_code;

typedef enum Film_damage_limit : uint32_t { film_damage_limit_populations = 12U, film_damage_limit_crowd = 128U, film_damage_limit_neighbors = 2U, film_damage_limit_overlap = 256U } Film_damage_limit;

typedef struct Film_marks {
    film_mark_code shape;
    film_place_code place MEANING("Whether marks travel with the strip, sit in the gate, or are one mark in one frame");
    float density PARAMETER(parameter_unit_one, 0.0F, 1.0e+4F, "Marks on a square centimeter of film") USUAL(0.0F, 100.0F);
    float gathering PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the film left between bursts of marks, 0 spreads them evenly");
    float burst PARAMETER(parameter_unit_micrometer, 100.0F, 1.0e+7F, "Size of a burst");
    float size PARAMETER(parameter_unit_micrometer, 1.0F, 1.0e+7F, "Median length or diameter");
    float size_spread PARAMETER(parameter_unit_one, 0.0F, 1.5F, "Deviation of the logarithm of size");
    float width PARAMETER(parameter_unit_micrometer, 0.5F, 5.0e+4F, "Width of a stroke, a fiber, a hypha or the rim of a stain");
    float taper PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a stroke's length over which its ends narrow");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Wander of an edge against its size");
    float angle PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Direction against the travel of the film");
    float angle_spread PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Deviation of the direction");
    float curl PARAMETER(parameter_unit_radian, 0.0F, 12.0F, "Turn from one end to the other");
    float depth PARAMETER(parameter_unit_micrometer, 0.0F, 1.0e+4F, "Depth cut from the surface, past the last layer for a hole") USUAL(0.0F, 30.0F);
    float depth_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the depth that varies from mark to mark and along a mark");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Density of the matter of the mark");
    float height PARAMETER(parameter_unit_micrometer, 0.0F, 2000.0F, "Distance of the mark from the plane in focus") USUAL(0.0F, 200.0F);
    float shadow PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Density of the shadow the mark casts on the film, against its own");
    packed_float2 position PARAMETER(parameter_unit_micrometer, -1.0e+5F, 1.0e+5F, "Place of a single mark from the middle of its frame");
    uint32_t frame MEANING("Frame of a single mark");
    metal_seed_parameters seed;
} Film_marks;

typedef struct Film_damage {
    Film_format format;
    metal_grid_origin origin MEANING("Pixel of the frame at the first pixel of the picture");
    packed_float2 frame PARAMETER(parameter_unit_micrometer, 1000.0F, 3.0e+5F, "Width and height of the frame on the film");
    float pitch PARAMETER(parameter_unit_micrometer, 1000.0F, 3.0e+5F, "Travel of the film from frame to frame");
    uint32_t index MEANING("Number of the frame on the strip");
    float defocus PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Blur of matter above the film for each um of height, the reciprocal of the f-number") USUAL(0.1F, 0.5F);
    packed_float2 lamp MEANING("Travel of a shadow across the film for each um of height");
    packed_float3 fading PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the cyan, magenta and yellow dye lost with age");
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of density over the film from uneven development");
    float unevenness_size PARAMETER(parameter_unit_micrometer, 100.0F, 1.0e+6F, "Size of the uneven areas");
    metal_seed_parameters seed;
    uint32_t populations PARAMETER(parameter_unit_one, 0.0F, 12.0F, "Records of marks that follow");
} Film_damage;

typedef struct Picture_damage {
    Film_damage damage;
    film_stock_code stock MEANING("Stock whose layers the marks cut");
} Picture_damage;

typedef struct Flicker_stops {
    float depth PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Swing of the exposure from frame to frame in stops") USUAL(0.0F, 0.5F);
    float position MEANING("Place along the noise the exposure follows");
    metal_octaves_parameters octaves;
    metal_seed_parameters seed;
} Flicker_stops;

typedef struct Flicker_gain {
    metal_table_texture stops MEANING("Output of flicker_stops, one texel");
} Flicker_gain;

typedef struct Film_gate {
    Film_format format;
    metal_grid_origin origin MEANING("Pixel of the frame at the first pixel of the picture");
    packed_float2 frame PARAMETER(parameter_unit_micrometer, 1000.0F, 3.0e+5F, "Width and height of the frame on the film");
    float opening PARAMETER(parameter_unit_one, 0.5F, 1.0F, "Share of the frame the gate shows");
    float corner PARAMETER(parameter_unit_micrometer, 0.0F, 1.0e+4F, "Radius of the corners of the opening");
    float edge PARAMETER(parameter_unit_micrometer, 0.0F, 1000.0F, "Blur of the edge of the opening");
    packed_float2 weave PARAMETER(parameter_unit_micrometer, 0.0F, 1000.0F, "Deviation of the picture across and along the film") USUAL(0.0F, 30.0F);
    float phase MEANING("Place along the noise the picture's place follows, time in seconds times changes a second");
    float jump PARAMETER(parameter_unit_micrometer, 0.0F, 5000.0F, "Deviation of the step from frame to frame along the film");
    float breathing PARAMETER(parameter_unit_micrometer, 0.0F, 1000.0F, "Deviation of the film out of the plane in focus") USUAL(0.0F, 60.0F);
    float defocus PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Blur for each um out of focus, the reciprocal of the f-number");
    float focal_length PARAMETER(parameter_unit_micrometer, 1.0e+3F, 1.0e+6F, "Focal length of the projector or scanner lens");
    uint32_t index MEANING("Number of the frame on the strip");
    metal_seed_parameters seed;
} Film_gate;

static_assert(sizeof(Film_marks) == 96U && alignof(Film_marks) == 4U);
static_assert(sizeof(Film_damage) == 80U && sizeof(Picture_damage) == 84U && sizeof(Flicker_stops) == 44U && sizeof(Flicker_gain) == 8U && sizeof(Film_gate) == 80U);

// --- [VALUES] --------------------------------------------------------------------------

PRESET Film_marks film_marks_dust = {
    .shape = film_mark_code_particle,
    .density = 25.0F,
    .gathering = 0.3F,
    .burst = 9.0e+3F,
    .size = 14.0F,
    .size_spread = 0.9F,
    .roughness = 0.75F,
    .angle_spread = 3.1415927F,
    .opacity = 1.6F,
    .height = 14.0F,
    .shadow = 0.25F
};
PRESET Film_marks film_marks_lint = {
    .shape = film_mark_code_fiber,
    .density = 0.5F,
    .gathering = 0.2F,
    .burst = 9.0e+3F,
    .size = 700.0F,
    .size_spread = 0.6F,
    .width = 9.0F,
    .angle_spread = 3.1415927F,
    .curl = 4.5F,
    .opacity = 1.7F,
    .height = 28.0F,
    .shadow = 0.3F
};
PRESET Film_marks film_marks_gate_hair = {
    .shape = film_mark_code_fiber,
    .place = film_place_code_gate,
    .density = 0.12F,
    .size = 3200.0F,
    .size_spread = 0.5F,
    .width = 34.0F,
    .angle_spread = 3.1415927F,
    .curl = 2.4F,
    .opacity = 2.2F,
    .height = 90.0F,
    .shadow = 0.1F
};
PRESET Film_marks film_marks_scratches = {
    .shape = film_mark_code_stroke,
    .density = 0.25F,
    .gathering = 0.6F,
    .burst = 6.0e+4F,
    .size = 2.6e+4F,
    .size_spread = 0.9F,
    .width = 11.0F,
    .taper = 0.2F,
    .angle_spread = 0.012F,
    .curl = 0.02F,
    .depth = 6.0F,
    .depth_spread = 0.95F,
    .opacity = 0.2F
};
PRESET Film_marks film_marks_abrasion = {
    .shape = film_mark_code_stroke,
    .density = 14.0F,
    .gathering = 0.7F,
    .burst = 5.0e+3F,
    .size = 1500.0F,
    .size_spread = 0.7F,
    .width = 7.0F,
    .taper = 0.2F,
    .angle = 0.25F,
    .angle_spread = 0.35F,
    .curl = 0.25F,
    .depth = 3.0F,
    .depth_spread = 1.0F,
    .opacity = 0.12F
};
PRESET Film_marks film_marks_cinch = {
    .shape = film_mark_code_stroke,
    .density = 60.0F,
    .gathering = 0.88F,
    .burst = 7.0e+3F,
    .size = 2600.0F,
    .size_spread = 0.45F,
    .width = 9.0F,
    .taper = 0.2F,
    .angle = 0.05F,
    .angle_spread = 0.03F,
    .depth = 4.0F,
    .depth_spread = 0.9F,
    .opacity = 0.12F
};
PRESET Film_marks film_marks_chips = {
    .shape = film_mark_code_particle,
    .density = 1.2F,
    .gathering = 0.5F,
    .burst = 1.5e+4F,
    .size = 60.0F,
    .size_spread = 0.8F,
    .roughness = 0.75F,
    .angle_spread = 3.1415927F,
    .depth = 24.0F,
    .depth_spread = 0.6F
};
PRESET Film_marks film_marks_mold = {
    .shape = film_mark_code_mold,
    .density = 0.35F,
    .gathering = 0.5F,
    .burst = 1.2e+4F,
    .size = 4200.0F,
    .size_spread = 0.5F,
    .width = 13.0F,
    .angle_spread = 3.1415927F,
    .depth = 9.0F,
    .depth_spread = 0.7F,
    .opacity = 0.18F
};
PRESET Film_marks film_marks_water = {
    .shape = film_mark_code_water, .density = 0.2F, .gathering = 0.2F, .burst = 2.0e+4F, .size = 4200.0F, .size_spread = 0.6F, .width = 26.0F, .roughness = 0.45F, .angle_spread = 0.6F, .opacity = 0.3F
};
PRESET Film_marks film_marks_tear = {
    .shape = film_mark_code_stroke, .place = film_place_code_frame, .size = 1.8e+4F, .width = 420.0F, .taper = 1.0F, .roughness = 0.12F, .angle = 1.4F, .depth = 1.0e+4F, .shadow = 0.5F
};
PRESET Film_marks film_marks_splice = {.shape = film_mark_code_stroke, .place = film_place_code_frame, .size = 1.0e+5F, .width = 900.0F, .angle = 1.5708F, .opacity = 0.25F};
PRESET Film_marks film_marks_tape = {.shape = film_mark_code_stroke, .place = film_place_code_frame, .size = 1.0e+5F, .width = 7000.0F, .angle = 1.5708F, .opacity = 0.08F};

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/gradient_noise.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/textures.h"
#include "stocks.h"

struct Film_wear {
    float depth;
    float density;

    friend auto operator+(const Film_wear a, const Film_wear b) -> Film_wear { return {metal::max(a.depth, b.depth), a.density + b.density}; }
};

struct Film_mark {
    Film_marks kind;
    float size;
    float turn;
    float blur;
    uint key;
    float4 draw;
    float2 local;

    [[gnu::always_inline]] static auto drawn(const Film_marks kind, const float2 apart, const uint4 words, const float blur) -> Film_mark {
        constexpr float widest = 2.5F;
        const float4 shape = unit_draws(words);
        const float size = kind.size * metal::exp(kind.size_spread * metal::clamp(normal_quantile(shape.x), -widest, widest));
        const float turned = kind.angle_spread > 1.0F ? 2.0F * shape.y - 1.0F : normal_quantile(shape.y);
        const auto across = metal::transpose(rotation(M_PI_2_F + kind.angle + kind.angle_spread * turned));
        return {kind, size, kind.curl * (2.0F * shape.z - 1.0F), blur, words.w, unit_draws(pcg(words)), across * apart};
    }

    [[gnu::always_inline]] auto reached() const -> bool {
        constexpr float tails = 6.0F;
        const bool slender = kind.shape == film_mark_code_stroke;
        const float2 bound = size * (slender ? float2(0.5F, 0.125F * metal::abs(turn) + 1.5F * kind.roughness) : float2(1.0F)) + tails * kind.width + blur;
        return metal::all(metal::abs(local) < bound);
    }

    template <typename Point>
    auto noise(const Point at, const float scale, const uint stream) const -> float {
        return gradient_noise(at / scale, branch(key, stream));
    }

    template <typename Point>
    auto uneven(const Point at, const float scale, const uint stream) const -> float {
        constexpr float finer = 5.5F;
        constexpr float weaker = 0.45F;
        return noise(at, scale, 2U * stream) + weaker * noise(at, scale / finer, 2U * stream + 1U);
    }

    auto covered(const float edge, const float width) const -> float { return shape_coverage(edge, blur) * metal::saturate(width / blur); }

    auto held(const float share, const float force) const -> Film_wear { return {share * kind.depth * metal::saturate(1.0F - kind.depth_spread * force), share * kind.opacity}; }

    // --- [CURVES]

    auto unrolled(const float2 at) const -> float2 {
        const float radius = safe_div(size, turn, INFINITY);
        const float side = metal::sign(radius);
        const float2 out(at.x, radius - at.y);
        return metal::isfinite(radius) ? float2(metal::precise::atan2(out.x * side, out.y * side) * radius, radius - side * metal::length(out)) : at;
    }

    auto stroke() const -> Film_wear {
        constexpr float beats = 250.0F;
        const float2 path = unrolled(local);
        const float tip = metal::saturate(1.0F - 2.0F * metal::abs(path.x) / size);
        const float narrowed = metal::sqrt(metal::saturate(safe_div(tip, kind.taper, float(tip > 0.0F))));
        const float rough = kind.roughness > 0.0F ? kind.roughness * size * tip * uneven(path.x, 0.3F * size, 0U) : 0.0F;
        const float sway = rough + 0.7F * kind.width * noise(path.x, beats * kind.width, 9U) * kind.taper;
        const float width = kind.width * narrowed;
        const float skipped = 1.4F * draw.x - uneven(path.x, beats * kind.width, 1U);
        const Film_wear cut = held(covered(metal::abs(path.y + sway) - 0.5F * width, width), skipped);
        const float lip = kind.shadow * float(tip > 0.0F) * metal::exp(-metal::max(metal::abs(path.y + sway) - 0.5F * width, 0.0F) / kind.width);
        return {cut.depth, cut.density + lip * float(cut.depth < kind.depth)};
    }

    auto fiber() const -> Film_wear {
        constexpr float waves = 0.7F * math_tau;
        const float swing = 0.04F * turn;
        constexpr float hooked = 0.2F;
        const float along = metal::clamp(local.x / size, -0.5F, 0.5F);
        const float phase = waves * along + math_tau * draw.x;
        const float hook = 1.6F * turn * (2.0F * draw.y - 1.0F);
        const float past = metal::max(along - hooked, 0.0F);
        const float2 path = unrolled(float2(local.x, local.y - size * (swing * (metal::sin(phase) - metal::sin(math_tau * draw.x)) + hook * past * past)));
        const float slope = swing * waves * metal::cos(phase) + 2.0F * hook * past;
        const float apart = metal::length(float2(metal::max(metal::abs(path.x) - 0.5F * size, 0.0F), path.y)) * metal::rsqrt(1.0F + slope * slope);
        const float width = kind.width * (0.8F + 0.35F * noise(path.x, 8.0F * kind.width, 2U));
        return held(covered(apart - 0.5F * width, width), 0.0F);
    }

    // --- [AREAS]

    auto outline(const float2 at) const -> float {
        const float radius = metal::length(at);
        const float2 heading = safe_div(at, float2(radius), float2(1.0F, 0.0F)) + 31.0F * draw.xy;
        return radius - 0.5F * size * metal::max(1.0F + kind.roughness * uneven(heading, 1.1F, 0U), 0.1F);
    }

    auto particle() const -> Film_wear {
        const float stretch = metal::mix(1.0F, 1.7F, draw.x * draw.x);
        const Film_wear body = held(covered(outline(local * float2(1.0F / stretch, stretch)), size * size / blur), draw.y);
        return {body.depth, body.density * (0.75F + 0.5F * noise(local, 0.3F * size, 2U))};
    }

    auto mold() const -> Film_wear {
        constexpr float trunks = 7.0F;
        constexpr float spacing = 14.0F;
        const float radius = metal::length(local);
        const float2 grew = local + 0.05F * size * metal::saturate(6.0F * radius / size) * float2(uneven(local, 0.22F * size, 0U), uneven(local, 0.22F * size, 1U));
        const float reach = metal::max(metal::length(grew), kind.width);
        const float extent = 0.5F * size * (0.75F + 0.6F * noise(local / radius, 0.6F, 4U));
        const float turned = metal::precise::atan2(grew.y, grew.x) / math_tau + 0.5F;
        const float web = fold(Steps<6U>(), 0.0F, [&](const uint level, const float thickest) {
            const float arms = trunks * float(1U << level);
            const float place = turned * arms;
            const float4 arm = unit_draws(pcg(uint4(uint(place), level, key, 0U)));
            const float lean = 0.35F * noise(float2(reach, 53.0F * kind.width * metal::floor(place)), 9.0F * kind.width * metal::exp2(0.5F * float(level)), 5U);
            const float offset = (metal::fract(place) - metal::mix(0.35F, 0.65F, arm.x) - lean) * math_tau * reach / arms;
            const float born = metal::saturate((reach / kind.width - spacing * arms * arm.w / math_tau) / 4.0F);
            const float ended = metal::saturate((extent * metal::mix(0.35F, 1.0F, arm.y) - reach) / (6.0F * kind.width));
            const float width = kind.width * metal::mix(0.35F, 0.9F, arm.z);
            return metal::max(thickest, born * ended * covered(metal::abs(offset) - 0.5F * width, width));
        });
        const float haze = metal::saturate(1.0F - reach / extent) * metal::saturate(0.4F + 1.4F * noise(local, 0.1F * size, 6U));
        return held(web, draw.y) + held(0.12F * haze, 0.0F) + Film_wear{0.0F, kind.opacity * haze};
    }

    auto water() const -> Film_wear {
        const float edge = outline(local * float2(0.8F, 1.25F)) + 0.018F * size * uneven(local, 0.09F * size, 1U);
        const auto rim = [&](const float inside, const float strength, const uint stream) {
            const float from = edge + inside * size * (1.0F + 0.8F * noise(local, 0.25F * size, stream));
            const float kept = metal::smoothstep(-0.25F, 0.45F, uneven(local, 0.18F * size, stream));
            return strength * kept * metal::exp(-metal::abs(from) / metal::max(kind.width * (from > 0.0F ? 0.2F : 0.6F + 2.0F * draw.w), 0.5F * blur));
        };
        const float silt = metal::saturate(-edge / (0.35F * size)) * metal::max(uneven(local, 0.06F * size, 2U), 0.0F);
        return {0.0F, kind.opacity * (rim(0.0F, 1.0F, 3U) + rim(0.06F * (1.0F + draw.x), 0.35F, 4U) + rim(0.17F * (1.0F + draw.y), 0.2F, 5U) + 0.35F * silt)};
    }

    [[gnu::always_inline]] auto wear() const -> Film_wear {
        switch (kind.shape) {
        case film_mark_code_stroke:
            return stroke();
        case film_mark_code_particle:
            return particle();
        case film_mark_code_fiber:
            return fiber();
        case film_mark_code_mold:
            return mold();
        case film_mark_code_water:
            return water();
        }
    }
};

struct Film_population {
    Film_marks kind;
    float2 place;
    float2 reach;
    float2 cell;
    int2 first;
    uint2 span;
    int row;
    float expected;
    uint places;
    uint field;
    float blur;
    float shadow;
    uint order;
    uint count;

    struct Candidate {
        Film_mark mark;
        float4 where;
        float2 along;
        bool near;
    };

    [[gnu::always_inline]] auto candidate(const uint step) const -> Candidate {
        const uint corner = step / places;
        const int2 at = first + int2(uint2(corner % span.x, corner / span.x));
        const uint4 words = pcg(uint4(uint2(at + int2(0, row)), step % places, field));
        const float4 where = unit_draws(words);
        const float2 apart = place - (float2(at) + where.xy) * cell;
        const bool single = kind.place == film_place_code_frame;
        return {
            Film_mark::drawn(kind, single ? place : apart, single ? pcg(uint4(field, kind.frame, 0U, 0U)) : pcg(words), blur),
            where,
            float2((float(at.x) + where.x) * cell.x, (float(at.y + row) + where.y) * cell.y) / kind.burst,
            single || (where.z * float(places) < expected && metal::all(metal::abs(apart) < reach))
        };
    }

    [[gnu::always_inline]] auto reached(const uint step) const -> bool {
        const Candidate held = candidate(step);
        return held.near && held.mark.reached();
    }

    [[gnu::always_inline]] auto wear(const uint step) const -> Film_wear {
        const Candidate held = candidate(step);
        const auto gathered = [&] {
            const float level = normal_survival(-3.0F * gradient_noise(held.along, branch(field, 1U)));
            return held.where.w * (1.0F - kind.gathering) < 4.0F * (level - kind.gathering);
        };
        const bool kept = kind.place == film_place_code_frame || kind.gathering == 0.0F || gathered();
        const Film_wear own = kept ? held.mark.wear() : Film_wear{0.0F, 0.0F};
        return shadow > 0.0F ? Film_wear{0.0F, shadow * own.density} : own;
    }
};

struct Film_strip {
    Film_damage film;
    float2 at;

    [[gnu::always_inline]] auto population(const Film_marks kind, const uint order) const -> Film_population {
        constexpr float square_centimeter = 1.0e+8F;
        constexpr float largest = 2.5F;
        constexpr uint most = film_damage_limit_crowd;
        const bool single = kind.place == film_place_code_frame;
        const bool shaded = (order & 1U) != 0U;
        const float2 point = at - (shaded ? float2(film.lamp) * kind.height : float2(0.0F));
        const float blur = metal::length(float2(film.format.pixel, kind.height * (shaded ? 1.0F : film.defocus)));
        const float turned = kind.shape == film_mark_code_stroke ? metal::sin(metal::min(metal::abs(kind.angle) + largest * kind.angle_spread + 0.5F * kind.curl, M_PI_2_F)) : 1.0F;
        const float2 reach = 0.5F * kind.size * metal::exp(largest * kind.size_spread) * float2(turned, 1.0F) + 2.0F * kind.width + blur;
        const float crowd = kind.density / square_centimeter;
        const float tall = metal::ceil(2.0F * reach.y);
        const float2 cell(metal::max(2.0F * reach.x, 1.0F / (crowd * tall)), tall);
        const float expected = metal::min(crowd * cell.x * cell.y, float(most));
        const uint places = single ? 1U : metal::max(uint(metal::ceil(expected)), 1U);
        const ulong travelled = ulong(kind.place == film_place_code_strip ? film.index : 0U) * ulong(film.pitch);
        const float2 place = point + float2(0.0F, float(travelled % ulong(tall)));
        const float2 first = metal::floor((place - reach) / cell);
        const uint2 span = uint2(metal::clamp(metal::floor((place + reach) / cell) - first + 1.0F, 1.0F, float(film_damage_limit_neighbors)));
        const bool shown = (single ? kind.frame == film.index : kind.density > 0.0F) && (!shaded || (kind.height > 0.0F && kind.shadow > 0.0F));
        return {
            kind,
            single ? point - float2(kind.position) : place,
            reach,
            cell,
            int2(first),
            span,
            int(travelled / ulong(tall)),
            expected,
            places,
            seeded(kind.seed),
            blur,
            shaded ? kind.shadow : 0.0F,
            order,
            !shown   ? 0U
            : single ? 1U
                     : span.x * span.y * places
        };
    }

    template <typename Marks>
    auto worn(const Marks marks) const -> Film_wear {
        constexpr uint sides = 2U;
        constexpr uint candidates = uint(film_damage_limit_neighbors) * uint(film_damage_limit_neighbors) * uint(film_damage_limit_crowd);
        constexpr uint groups = sides * uint(film_damage_limit_populations);
        const auto opened = [&](const uint order) __attribute__((always_inline)) { return population(marks[order / sides], order); };
        metal::array<ushort, film_damage_limit_overlap> reached;
        const uint found = fold_groups(Steps<groups*(candidates + 1U)>(),
            sides * Steps<film_damage_limit_populations>(film.populations).count,
            0U,
            opened,
            [&](const thread Film_population& held, const uint step, const uint count) __attribute__((always_inline)) {
                const bool kept = count < uint(film_damage_limit_overlap) && held.reached(step);
                kept ? void(reached[count] = ushort(held.order * candidates + step)) : void();
                return count + uint(kept);
            });
        return fold(Steps<film_damage_limit_overlap>(found), Film_wear{0.0F, 0.0F}, [&](const uint index, const Film_wear held) {
            return held + opened(reached[index] / candidates).wear(reached[index] % candidates);
        });
    }
};

template <typename Marks>
static inline auto damaged(const float4 dyes, const uint2 at, const Film_damage film, const Marks marks, const float3 depths) -> float4 {
    const float2 point = shading::sample_position(at + uint2(film.origin.x, film.origin.y)) * film.format.pixel - 0.5F * float2(film.frame);
    const Film_wear worn = Film_strip{film, point}.worn(marks);
    const auto uneven = [&] { return 2.0F * film.unevenness * gradient_noise((point + float2(0.0F, float(film.index) * film.pitch)) / film.unevenness_size, seeded(film.seed)); };
    const float developed = film.unevenness > 0.0F ? 1.0F + uneven() : 1.0F;
    const float3 tops = layered([&](const int layer) {
        const float3 above = metal::select(float3(0.0F), depths, depths < depths[layer]);
        return metal::max3(above.x, above.y, above.z);
    });
    const float3 kept = 1.0F - metal::saturate((worn.depth - tops) / (depths - tops));
    return float4(dyes.rgb * kept * (1.0F - float3(film.fading)) * developed, dyes.a + worn.density);
}

template <typename Marks>
static inline auto damaged(const float4 color, const uint2 at, const Picture_damage picture, const Marks marks) -> float4 {
    const float4 dyes(metal::max(-metal::log10(metal::max(unpremultiply_translucent(color).rgb, FLT_MIN)), 0.0F), 0.0F);
    const float4 left = damaged(dyes, at, picture.damage, marks, Film_curve{film_stock(picture.stock, nullptr), {}}.depths());
    return float4(color.a * metal::exp10(-left.rgb - left.a), color.a);
}

static inline auto flicker_stops(const Flicker_stops lamp) -> float {
    const uint field = seeded(lamp.seed);
    return lamp.depth * fbm(lamp.position + unit_draws(int4(0), field).x, lamp.octaves, field);
}
#endif
