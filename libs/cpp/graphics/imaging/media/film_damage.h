#pragma once

#include "../../shading/hash.h"
#include "../../shading/noise.h"
#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "emulsions.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum film_mark_code : uint32_t { film_mark_code_stroke, film_mark_code_particle, film_mark_code_fiber, film_mark_code_mold, film_mark_code_water } film_mark_code;

typedef enum film_place_code : uint32_t { film_place_code_strip, film_place_code_gate, film_place_code_frame } film_place_code;

typedef enum Film_damage_limit : uint32_t { film_damage_limit_populations = 12U, film_damage_limit_crowd = 128U } Film_damage_limit;

typedef struct Film_marks {
    film_mark_code shape;
    film_place_code place MEANING("Whether marks travel with the strip, sit in the gate, or are one mark in one frame");
    float density PARAMETER(parameter_unit_one, 0.0F, 1.0E+4F, "Marks on a square centimeter of film") USUAL(0.0F, 100.0F);
    float gathering PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the film left between bursts of marks, 0 spreads them evenly");
    float burst PARAMETER(parameter_unit_micrometer, 100.0F, 1.0E+7F, "Size of a burst");
    float size PARAMETER(parameter_unit_micrometer, 1.0F, 1.0E+7F, "Median length or diameter");
    float size_spread PARAMETER(parameter_unit_one, 0.0F, 1.5F, "Deviation of the logarithm of size");
    float width PARAMETER(parameter_unit_micrometer, 0.5F, 5.0E+4F, "Width of a stroke, a fiber, a hypha or the rim of a stain");
    float taper PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a stroke's length over which its ends narrow");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Wander of an edge against its size");
    float angle PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Direction against the travel of the film");
    float angle_spread PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Deviation of the direction");
    float curl PARAMETER(parameter_unit_radian, 0.0F, 12.0F, "Turn from one end to the other");
    float depth PARAMETER(parameter_unit_micrometer, 0.0F, 1.0E+4F, "Depth cut from the surface, past the last layer for a hole") USUAL(0.0F, 30.0F);
    float depth_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the depth that varies from mark to mark and along a mark");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Density of the matter of the mark");
    float height PARAMETER(parameter_unit_micrometer, 0.0F, 2000.0F, "Distance of the mark from the plane in focus") USUAL(0.0F, 200.0F);
    float shadow PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Density of the shadow the mark casts on the film, against its own");
    packed_float2 position PARAMETER(parameter_unit_micrometer, -1.0E+5F, 1.0E+5F, "Place of a single mark from the middle of its frame");
    uint32_t frame MEANING("Frame of a single mark");
    metal_seed_parameters seed;
} Film_marks;

typedef struct Film_damage {
    Film_format format;
    metal_grid_origin origin MEANING("Pixel of the frame at the first pixel of the picture");
    packed_float2 frame PARAMETER(parameter_unit_micrometer, 1000.0F, 3.0E+5F, "Width and height of the frame on the film");
    float pitch PARAMETER(parameter_unit_micrometer, 1000.0F, 3.0E+5F, "Travel of the film from frame to frame");
    uint32_t index MEANING("Number of the frame on the strip");
    float defocus PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Blur of matter above the film for each um of height, the reciprocal of the f-number") USUAL(0.1F, 0.5F);
    packed_float2 lamp MEANING("Travel of a shadow across the film for each um of height");
    packed_float3 fading PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the cyan, magenta and yellow dye lost with age");
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of density over the film from uneven development");
    float unevenness_size PARAMETER(parameter_unit_micrometer, 100.0F, 1.0E+6F, "Size of the uneven areas");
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
    packed_float2 frame PARAMETER(parameter_unit_micrometer, 1000.0F, 3.0E+5F, "Width and height of the frame on the film");
    float opening PARAMETER(parameter_unit_one, 0.5F, 1.0F, "Share of the frame the gate shows");
    float corner PARAMETER(parameter_unit_micrometer, 0.0F, 1.0E+4F, "Radius of the corners of the opening");
    float edge PARAMETER(parameter_unit_micrometer, 0.0F, 1000.0F, "Blur of the edge of the opening");
    packed_float2 weave PARAMETER(parameter_unit_micrometer, 0.0F, 1000.0F, "Deviation of the picture across and along the film") USUAL(0.0F, 30.0F);
    float phase MEANING("Place along the noise the picture's place follows, time in seconds times changes a second");
    float jump PARAMETER(parameter_unit_micrometer, 0.0F, 5000.0F, "Deviation of the step from frame to frame along the film");
    float breathing PARAMETER(parameter_unit_micrometer, 0.0F, 1000.0F, "Deviation of the film out of the plane in focus") USUAL(0.0F, 60.0F);
    float defocus PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Blur for each um out of focus, the reciprocal of the f-number");
    float focal_length PARAMETER(parameter_unit_micrometer, 1.0E+3F, 1.0E+6F, "Focal length of the projector or scanner lens");
    uint32_t index MEANING("Number of the frame on the strip");
    metal_seed_parameters seed;
} Film_gate;

typedef struct Film_burn {
    Film_format format;
    metal_grid_origin origin MEANING("Pixel of the frame at the first pixel of the picture");
    packed_float2 frame PARAMETER(parameter_unit_micrometer, 1000.0F, 3.0E+5F, "Width and height of the frame on the film");
    packed_float2 center PARAMETER(parameter_unit_micrometer, -1.0E+5F, 1.0E+5F, "Hottest place of the lamp from the middle of the frame");
    float heat PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Heat at that place against the heat that melts the base, growing while the frame stands still") USUAL(0.0F, 10.0F);
    float beam PARAMETER(parameter_unit_micrometer, 100.0F, 1.0E+5F, "Deviation of the lamp's spot on the film") USUAL(2.0E+3F, 1.0E+4F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Deviation of the heat from place to place") USUAL(0.0F, 0.4F);
    float tongues PARAMETER(parameter_unit_micrometer, 10.0F, 1.0E+5F, "Distance between tongues of the front");
    float rim PARAMETER(parameter_unit_micrometer, 0.0F, 5000.0F, "Width of the charred rim");
    float scorch PARAMETER(parameter_unit_micrometer, 1.0F, 2.0E+4F, "Reach of the browning around the hole");
    float bubbles PARAMETER(parameter_unit_micrometer, 1.0F, 5000.0F, "Median diameter of the bubbles the emulsion boils into");
    metal_seed_parameters seed;
} Film_burn;

static_assert(sizeof(Film_marks) == 96U && alignof(Film_marks) == 4U);
static_assert(sizeof(Film_damage) == 80U && sizeof(Picture_damage) == 84U && sizeof(Flicker_stops) == 32U && sizeof(Flicker_gain) == 8U && sizeof(Film_gate) == 80U && sizeof(Film_burn) == 72U);

// --- [VALUES] --------------------------------------------------------------------------

PRESET Film_marks film_marks_dust = {.shape = film_mark_code_particle, .density = 25.0F, .gathering = 0.3F, .burst = 9.0E+3F, .size = 14.0F, .size_spread = 0.9F, .roughness = 0.75F, .angle_spread = 3.1415927F, .opacity = 1.6F, .height = 14.0F, .shadow = 0.25F};
PRESET Film_marks film_marks_lint = {.shape = film_mark_code_fiber, .density = 0.5F, .gathering = 0.2F, .burst = 9.0E+3F, .size = 700.0F, .size_spread = 0.6F, .width = 9.0F, .angle_spread = 3.1415927F, .curl = 4.5F, .opacity = 1.7F, .height = 28.0F, .shadow = 0.3F};
PRESET Film_marks film_marks_gate_hair = {.shape = film_mark_code_fiber, .place = film_place_code_gate, .density = 0.12F, .size = 3200.0F, .size_spread = 0.5F, .width = 34.0F, .angle_spread = 3.1415927F, .curl = 2.4F, .opacity = 2.2F, .height = 90.0F, .shadow = 0.1F};
PRESET Film_marks film_marks_scratches = {.shape = film_mark_code_stroke, .density = 0.25F, .gathering = 0.6F, .burst = 6.0E+4F, .size = 2.6E+4F, .size_spread = 0.9F, .width = 11.0F, .taper = 0.2F, .angle_spread = 0.012F, .curl = 0.02F, .depth = 6.0F, .depth_spread = 0.95F, .opacity = 0.2F};
PRESET Film_marks film_marks_abrasion = {.shape = film_mark_code_stroke, .density = 14.0F, .gathering = 0.7F, .burst = 5.0E+3F, .size = 1500.0F, .size_spread = 0.7F, .width = 7.0F, .taper = 0.2F, .angle = 0.25F, .angle_spread = 0.35F, .curl = 0.25F, .depth = 3.0F, .depth_spread = 1.0F, .opacity = 0.12F};
PRESET Film_marks film_marks_cinch = {.shape = film_mark_code_stroke, .density = 60.0F, .gathering = 0.88F, .burst = 7.0E+3F, .size = 2600.0F, .size_spread = 0.45F, .width = 9.0F, .taper = 0.2F, .angle = 0.05F, .angle_spread = 0.03F, .depth = 4.0F, .depth_spread = 0.9F, .opacity = 0.12F};
PRESET Film_marks film_marks_chips = {.shape = film_mark_code_particle, .density = 1.2F, .gathering = 0.5F, .burst = 1.5E+4F, .size = 60.0F, .size_spread = 0.8F, .roughness = 0.75F, .angle_spread = 3.1415927F, .depth = 24.0F, .depth_spread = 0.6F};
PRESET Film_marks film_marks_mold = {.shape = film_mark_code_mold, .density = 0.35F, .gathering = 0.5F, .burst = 1.2E+4F, .size = 4200.0F, .size_spread = 0.5F, .width = 13.0F, .angle_spread = 3.1415927F, .depth = 9.0F, .depth_spread = 0.7F, .opacity = 0.18F};
PRESET Film_marks film_marks_water = {.shape = film_mark_code_water, .density = 0.2F, .gathering = 0.2F, .burst = 2.0E+4F, .size = 4200.0F, .size_spread = 0.6F, .width = 26.0F, .roughness = 0.45F, .angle_spread = 0.6F, .opacity = 0.3F};
PRESET Film_marks film_marks_tear = {.shape = film_mark_code_stroke, .place = film_place_code_frame, .size = 1.8E+4F, .width = 420.0F, .taper = 1.0F, .roughness = 0.12F, .angle = 1.4F, .depth = 1.0E+4F, .shadow = 0.5F};
PRESET Film_marks film_marks_splice = {.shape = film_mark_code_stroke, .place = film_place_code_frame, .size = 1.0E+5F, .width = 900.0F, .angle = 1.5708F, .opacity = 0.25F};
PRESET Film_marks film_marks_tape = {.shape = film_mark_code_stroke, .place = film_place_code_frame, .size = 1.0E+5F, .width = 7000.0F, .angle = 1.5708F, .opacity = 0.08F};

PRESET Film_burn film_burn_stuck_frame = {.heat = 1.5F, .beam = 3000.0F, .unevenness = 0.22F, .tongues = 2400.0F, .rim = 60.0F, .scorch = 1100.0F, .bubbles = 260.0F};

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

#include "film_stocks.h"
#include "../../shading/color.h"
#include "../../shading/fields.h"
#include "../../shading/gradient_noise.h"
#include "../../shading/sampling.h"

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

    auto covered(const float edge, const float width) const -> float { return field_coverage(edge, blur) * metal::saturate(width / blur); }

    auto held(const float share, const float force) const -> Film_wear { return {share * kind.depth * metal::saturate(1.0F - kind.depth_spread * force), share * kind.opacity}; }

    // --- [CURVES]

    auto unrolled(const float2 at) const -> float2 {
        const float radius = safe_div(size, turn, INFINITY);
        const float side = metal::sign(radius);
        const float2 out(at.x, radius - at.y);
        return metal::isfinite(radius) ? float2(metal::precise::atan2(out.x * side, out.y * side) * radius, radius - side * metal::length(out)) : at;
    }

    auto stroke(const float2 at) const -> Film_wear {
        constexpr float beats = 250.0F;
        const float2 path = unrolled(at);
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

    auto fiber(const float2 at) const -> Film_wear {
        constexpr float waves = 0.7F * math_tau;
        const float swing = 0.04F * turn;
        constexpr float hooked = 0.2F;
        const float along = metal::clamp(at.x / size, -0.5F, 0.5F);
        const float phase = waves * along + math_tau * draw.x;
        const float hook = 1.6F * turn * (2.0F * draw.y - 1.0F);
        const float past = metal::max(along - hooked, 0.0F);
        const float2 path = unrolled(float2(at.x, at.y - size * (swing * (metal::sin(phase) - metal::sin(math_tau * draw.x)) + hook * past * past)));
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

    auto particle(const float2 at) const -> Film_wear {
        const float stretch = metal::mix(1.0F, 1.7F, draw.x * draw.x);
        const Film_wear body = held(covered(outline(at * float2(1.0F / stretch, stretch)), size * size / blur), draw.y);
        return {body.depth, body.density * (0.75F + 0.5F * noise(at, 0.3F * size, 2U))};
    }

    auto mold(const float2 at) const -> Film_wear {
        constexpr float trunks = 7.0F;
        constexpr float spacing = 14.0F;
        const float radius = metal::length(at);
        const float2 grew = at + 0.05F * size * metal::saturate(6.0F * radius / size) * float2(uneven(at, 0.22F * size, 0U), uneven(at, 0.22F * size, 1U));
        const float reach = metal::max(metal::length(grew), kind.width);
        const float extent = 0.5F * size * (0.75F + 0.6F * noise(at / radius, 0.6F, 4U));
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
        const float haze = metal::saturate(1.0F - reach / extent) * metal::saturate(0.4F + 1.4F * noise(at, 0.1F * size, 6U));
        return held(web, draw.y) + held(0.12F * haze, 0.0F) + Film_wear{0.0F, kind.opacity * haze};
    }

    auto water(const float2 at) const -> Film_wear {
        const float edge = outline(at * float2(0.8F, 1.25F)) + 0.018F * size * uneven(at, 0.09F * size, 1U);
        const auto rim = [&](const float inside, const float strength, const uint stream) {
            const float from = edge + inside * size * (1.0F + 0.8F * noise(at, 0.25F * size, stream));
            const float kept = metal::smoothstep(-0.25F, 0.45F, uneven(at, 0.18F * size, stream));
            return strength * kept * metal::exp(-metal::abs(from) / metal::max(kind.width * (from > 0.0F ? 0.2F : 0.6F + 2.0F * draw.w), 0.5F * blur));
        };
        const float silt = metal::saturate(-edge / (0.35F * size)) * metal::max(uneven(at, 0.06F * size, 2U), 0.0F);
        return {0.0F, kind.opacity * (rim(0.0F, 1.0F, 3U) + rim(0.06F * (1.0F + draw.x), 0.35F, 4U) + rim(0.17F * (1.0F + draw.y), 0.2F, 5U) + 0.35F * silt)};
    }

    auto operator()(const float2 at) const -> Film_wear {
        switch (kind.shape) {
        case film_mark_code_stroke:
            return stroke(at);
        case film_mark_code_particle:
            return particle(at);
        case film_mark_code_fiber:
            return fiber(at);
        case film_mark_code_mold:
            return mold(at);
        case film_mark_code_water:
            return water(at);
        }
    }
};

struct Film_strip {
    Film_damage film;
    float2 at;

    static auto placed(const Film_marks kind, const float2 apart, const uint4 words, const float blur) -> Film_wear {
        constexpr float widest = 2.5F;
        constexpr float tails = 6.0F;
        const float4 shape = unit_draws(words);
        const float size = kind.size * metal::exp(kind.size_spread * metal::clamp(normal_quantile(shape.x), -widest, widest));
        const float turned = kind.angle_spread > 1.0F ? 2.0F * shape.y - 1.0F : normal_quantile(shape.y);
        const float turn = kind.curl * (2.0F * shape.z - 1.0F);
        const float2 local = metal::transpose(rotation(M_PI_2_F + kind.angle + kind.angle_spread * turned)) * apart;
        const bool slender = kind.shape == film_mark_code_stroke;
        const float2 bound = size * (slender ? float2(0.5F, 0.125F * metal::abs(turn) + 1.5F * kind.roughness) : float2(1.0F)) + tails * kind.width + blur;
        return metal::all(metal::abs(local) < bound) ? Film_mark{kind, size, turn, blur, words.w, unit_draws(pcg(words))}(local) : Film_wear{0.0F, 0.0F};
    }

    auto scattered(const Film_marks kind, const float2 point, const float blur) const -> Film_wear {
        constexpr float square_centimeter = 1.0E+8F;
        constexpr float largest = 2.5F;
        constexpr uint most = film_damage_limit_crowd;
        constexpr uint neighbors = 2U;
        const uint field = seeded(kind.seed);
        const float turned = kind.shape == film_mark_code_stroke ? metal::sin(metal::min(metal::abs(kind.angle) + largest * kind.angle_spread + 0.5F * kind.curl, M_PI_2_F)) : 1.0F;
        const float2 reach = 0.5F * kind.size * metal::exp(largest * kind.size_spread) * float2(turned, 1.0F) + 2.0F * kind.width + blur;
        const float crowd = kind.density / square_centimeter;
        const float tall = metal::ceil(2.0F * reach.y);
        const float2 cell(metal::max(2.0F * reach.x, 1.0F / (crowd * tall)), tall);
        const float expected = metal::min(crowd * cell.x * cell.y, float(most));
        const uint places = uint(metal::ceil(expected));
        const ulong travelled = ulong(kind.place == film_place_code_strip ? film.index : 0U) * ulong(film.pitch);
        const int row = int(travelled / ulong(tall));
        const float2 place = point + float2(0.0F, float(travelled % ulong(tall)));
        const float2 first = metal::floor((place - reach) / cell);
        const uint2 span = uint2(metal::clamp(metal::floor((place + reach) / cell) - first + 1.0F, 1.0F, float(neighbors)));
        return fold(Steps<neighbors * neighbors * most>(span.x * span.y * places), Film_wear{0.0F, 0.0F}, [&](const uint step, const Film_wear held) {
            const uint order = step / places;
            const int2 corner = int2(first) + int2(uint2(order % span.x, order / span.x));
            const uint4 words = pcg(uint4(uint2(corner + int2(0, row)), step % places, field));
            const float4 where = unit_draws(words);
            const float2 apart = place - (float2(corner) + where.xy) * cell;
            const auto gathered = [&] {
                const float2 along = float2((float(corner.x) + where.x) * cell.x, (float(corner.y + row) + where.y) * cell.y) / kind.burst;
                const float level = normal_survival(-3.0F * gradient_noise(along, branch(field, 1U)));
                return kind.gathering == 0.0F || where.w * (1.0F - kind.gathering) < 4.0F * (level - kind.gathering);
            };
            const bool present = where.z * float(places) < expected && metal::all(metal::abs(apart) < reach);
            return present && gathered() ? held + placed(kind, apart, pcg(words), blur) : held;
        });
    }

    auto operator()(const Film_marks kind) const -> Film_wear {
        const float pixel = film.format.pixel;
        const auto worn = [&](const float2 point, const float blur) {
            const auto single = [&] { return kind.frame == film.index ? placed(kind, point - float2(kind.position), pcg(uint4(seeded(kind.seed), kind.frame, 0U, 0U)), blur) : Film_wear{0.0F, 0.0F}; };
            return kind.place == film_place_code_frame ? single() : kind.density > 0.0F ? scattered(kind, point, blur) : Film_wear{0.0F, 0.0F};
        };
        const Film_wear body = worn(at, metal::length(float2(pixel, kind.height * film.defocus)));
        const auto shade = [&] { return Film_wear{0.0F, kind.shadow * worn(at - float2(film.lamp) * kind.height, metal::length(float2(pixel, kind.height))).density}; };
        return kind.height > 0.0F && kind.shadow > 0.0F ? body + shade() : body;
    }
};

template <typename Marks>
static inline auto damaged(const float4 dyes, const uint2 at, const Film_damage film, const Marks marks, const float3 depths) -> float4 {
    const float2 point = shading::sample_position(at + uint2(film.origin.x, film.origin.y)) * film.format.pixel - 0.5F * float2(film.frame);
    const Film_strip strip{film, point};
    const Film_wear worn = fold(Steps<film_damage_limit_populations>(film.populations), Film_wear{0.0F, 0.0F}, [&](const uint index, const Film_wear held) { return held + strip(marks[index]); });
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

static inline auto burned(const float4 color, const uint2 at, const Film_burn burn) -> float4 {
    constexpr float3 lost(0.75F, 0.35F, 0.1F);
    constexpr float3 browned(0.1F, 0.4F, 0.95F);
    constexpr float charred = 2.6F;
    constexpr float walls = 0.55F;
    constexpr float packing = 1.3F;
    const uint field = seeded(burn.seed);
    const float pixel = burn.format.pixel;
    const float2 point = shading::sample_position(at + uint2(burn.origin.x, burn.origin.y)) * pixel - 0.5F * float2(burn.frame) - float2(burn.center);
    const float apart = metal::length(point);
    const auto drawn = [&](const float finer, const uint stream) { return gradient_noise(finer * point / burn.tongues, branch(field, stream)); };
    const float uneven = burn.unevenness * (drawn(1.0F, 0U) + 0.5F * drawn(2.3F, 1U) + 0.25F * drawn(6.0F, 2U));
    const float past = metal::log(metal::max(burn.heat, FLT_MIN)) + uneven - 0.5F * apart * apart / (burn.beam * burn.beam);
    const float ahead = -past * burn.beam * burn.beam / metal::max(apart, 0.6F * burn.beam);
    const float outside = metal::max(ahead, 0.0F);
    const float scorched = metal::exp(-outside / burn.scorch);
    const float pitch = packing * burn.bubbles;
    const int2 cell = int2(metal::floor(point / pitch));
    const float2 boiled = fold(Steps<9U>(), float2(0.0F), [&](const uint index, const float2 held) {
        const int2 near = cell + int2(uint2(index % 3U, index / 3U)) - 1;
        const float4 draw = unit_draws(int4(near, 0, 3), field);
        const float grown = metal::saturate(2.2F * (scorched - 0.25F) - draw.w);
        const float radius = metal::max(0.5F * burn.bubbles * metal::exp(0.5F * metal::min(normal_quantile(draw.z), 1.4F)) * grown, FLT_MIN);
        const float squared = metal::length_squared(point - (float2(near) + draw.xy) * pitch) / (radius * radius);
        const float seen = float(squared < 1.0F) * metal::saturate(0.5F * radius / pixel);
        const float2 bubble(metal::powr(squared, 4.0F), 1.0F - squared);
        return metal::max(held, seen * bubble);
    });
    const float3 dyes = metal::max(-metal::log10(metal::max(unpremultiply_translucent(color).rgb, FLT_MIN)), 0.0F);
    const float3 stained = dyes * (1.0F - scorched * lost) * (1.0F - 0.7F * boiled.y) + scorched * scorched * browned * (1.0F - 0.6F * boiled.y);
    const float char_density = charred * metal::exp(-outside / metal::max(burn.rim, pixel)) * float(burn.rim > 0.0F) + walls * boiled.x;
    const float3 left = metal::exp10(-(stained + char_density));
    return float4(color.a * metal::mix(left, float3(1.0F), field_coverage(-ahead, pixel)), color.a);
}

static inline auto flicker_stops(const Flicker_stops lamp) -> float {
    const uint field = seeded(lamp.seed);
    return lamp.depth * fbm(lamp.position + unit_draws(int4(0), field).x, lamp.octaves, field);
}
#endif
