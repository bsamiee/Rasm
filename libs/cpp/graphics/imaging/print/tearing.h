#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "variation.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

typedef enum Rip_table {
    rip_table_steps = 256U,
    rip_table_run = 16U,
    rip_table_runs = rip_table_steps / rip_table_run,
    rip_table_width MEANING("Points of the path, then the circle around each run of them, then the length of the whole, the side torn away and whether it starts inside the sheet") = rip_table_steps
        + rip_table_runs + 1U
} Rip_table;

typedef enum Tearing_limit { tearing_limit_rips = 16U, tearing_limit_points = 1024U, tearing_limit_fasteners = 32U } Tearing_limit;

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Paper_tear {
    packed_float4 sides MEANING("Depth of the tear from the left, top, right and bottom edge, meters. 0 leaves a cut edge");
    float wander PARAMETER(parameter_unit_meter, 1.0e-4F, 0.5F, "Distance between large turns of the tear");
    float core PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Width of the torn inner layer left bare beside the print");
} Paper_tear;

typedef enum Rip_action : uint32_t {
    rip_action_opened MEANING("The sheet parts along the line and closes at its end or at the first fastener it meets. A line that starts inside the sheet is a gash, closed at both ends"),
    rip_action_removed MEANING("What the line closes around is torn away, or what lies to its left where it stays open. Paper under a fastener stays")
} Rip_action;

typedef struct Paper_rip {
    uint32_t first MEANING("Its first point among the points of the sheet");
    uint32_t count PARAMETER(parameter_unit_one, 2.0F, 1024.0F, "Points of the drawn line");
    Rip_action action;
    float opening PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Widest gap of an opened rip, at the edge it starts from or in the middle of a gash") USUAL(0.0F, 0.02F);
    float following PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which the fibers turn the rip toward the grain of the sheet, 0 holding to the drawn line") USUAL(0.2F, 0.8F);
    float straying PARAMETER(parameter_unit_meter, 1.0e-4F, 0.1F, "Distance from the drawn line at which the hand pulls the rip back to it") USUAL(1.0e-3F, 0.01F);
    float core PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Mean width of the inner layer left bare where the sheet split through its thickness") USUAL(3.0e-4F, 5.0e-3F);
    float splitting PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the area torn away where the face alone came off and the inner layer stayed on what it was pasted to");
    float lift PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Height the lip of the tear stands off") USUAL(0.0F, 2.0e-3F);
} Paper_rip;

typedef enum Fastener_kind : uint32_t {
    fastener_kind_tape MEANING("Clear or colored strip with a serrated cut at each end"),
    fastener_kind_staple MEANING("Wire of the given length and thickness"),
    fastener_kind_pin MEANING("Round head"),
    fastener_kind_paste MEANING("Patch of paste behind the sheet, unseen from the front")
} Fastener_kind;

typedef struct Paper_fastener {
    Fastener_kind kind;
    packed_float2 center MEANING("Middle of it from the sheet's center, meters");
    packed_float2 size MEANING("Length and width, meters");
    float turn PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Direction of its length");
    packed_float4 color MEANING("Color of the plastic, wire or head in linear Rec.709, then the share of the sheet it hides. A clear tape hides little and tints what lies under it");
    float roughness PARAMETER(parameter_unit_one, 0.02F, 1.0F, "Roughness of its face");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.005F, "Height of it above the sheet") USUAL(4.0e-5F, 1.0e-3F);
} Paper_fastener;

static_assert(sizeof(Paper_tear) == 24U && sizeof(Paper_rip) == 36U && sizeof(Paper_fastener) == 48U && alignof(Paper_fastener) == 4U);

// --- [FASTENERS]

PRESET Paper_fastener paper_fastener_clear_tape = {.kind = fastener_kind_tape, .size = {0.06F, 0.019F}, .color = {0.93F, 0.86F, 0.62F, 0.06F}, .roughness = 0.18F, .thickness = 5.0e-5F};
PRESET Paper_fastener paper_fastener_masking_tape = {.kind = fastener_kind_tape, .size = {0.07F, 0.024F}, .color = {0.72F, 0.55F, 0.31F, 0.88F}, .roughness = 0.75F, .thickness = 1.3e-4F};
PRESET Paper_fastener paper_fastener_staple = {.kind = fastener_kind_staple, .size = {0.0125F, 6.0e-4F}, .color = {0.56F, 0.56F, 0.55F, 1.0F}, .roughness = 0.32F, .thickness = 5.0e-4F};
PRESET Paper_fastener paper_fastener_pin = {.kind = fastener_kind_pin, .size = {9.5e-3F, 9.5e-3F}, .color = {0.55F, 0.42F, 0.17F, 1.0F}, .roughness = 0.25F, .thickness = 1.2e-3F};
PRESET Paper_fastener paper_fastener_paste = {.kind = fastener_kind_paste, .size = {0.03F, 0.02F}, .roughness = 1.0F};

#ifdef __METAL_VERSION__

struct Rip_place {
    float inside;
    float bare;
    float2 toward;
    float left;
    float lift;
};

struct Fastened {
    float held;
    float4 color;
    float roughness;
    float height;
    float2 slope;
    float metal;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SIDES]

static inline auto least(const float4 values) -> float { return metal::min(metal::min(values.x, values.y), metal::min(values.z, values.w)); }

static inline auto ragged_depths(const float4 reach, const float2 point, const float wander, const float texel, const uint field) -> float4 {
    constexpr float crisp = 1.15F;
    constexpr float extreme_deviations = 2.3F;
    const auto depth = [&](const uint side) {
        const float along = side % 2U == 0U ? point.y : point.x;
        return reach[side] > 0.0F ? reach[side] * metal::saturate(0.5F + 0.5F / extreme_deviations * roughened(float2(along, 0.5F * wander), wander, texel, branch(field, side), crisp)) : 0.0F;
    };
    return float4(depth(0U), depth(1U), depth(2U), depth(3U));
}

// --- [FASTENERS]

template <typename Fastener>
static inline auto fastener_axes(const Fastener fastener, const float2 point) -> float2 {
    return rotation(-fastener.turn) * (point - float2(fastener.center));
}

template <typename Fastener>
static inline auto fastener_distance(const Fastener fastener, const float2 point) -> float {
    const float2 at = fastener_axes(fastener, point);
    const float2 extent = 0.5F * float2(fastener.size);
    const auto tape = [&] {
        constexpr float pitch = 1.6e-3F;
        const float tooth = 0.5F * metal::abs(at.y - pitch * metal::rint(at.y / pitch));
        return corner_distance(metal::abs(at.x) - extent.x + tooth, metal::abs(at.y) - extent.y);
    };
    const auto rounded = [&](const float radius) { return corner_distance(metal::abs(at.x) - extent.x + radius, metal::abs(at.y) - extent.y + radius) - radius; };
    return fastener.kind == fastener_kind_tape ? tape() : rounded(metal::min(extent.x, extent.y));
}

template <typename Fastener>
static inline auto fastened(const Fastener fastener, const float2 point, const float texel, const uint field) -> Fastened {
    const float distance = fastener_distance(fastener, point);
    const float held = fastener.kind == fastener_kind_paste ? 0.0F : shape_coverage(distance, texel);
    const float4 color(fastener.color);
    const auto laid = [&] {
        const bool strip = fastener.kind == fastener_kind_tape;
        const float2 at = fastener_axes(fastener, point);
        const float radius = 0.5F * metal::min(fastener.size[0], fastener.size[1]);
        const float across = metal::clamp(1.0F + distance / radius, 0.0F, 0.98F);
        const float crown = metal::sqrt(1.0F - across * across);
        const float2 outward = fastener.kind == fastener_kind_pin ? safe_normalize(at) : float2(0.0F, metal::sign(at.y));
        const float bubbles = strip ? metal::smoothstep(1.1F, 1.6F, roughened(at, 5.0e-3F, texel, field)) * (1.0F - color.a) : 0.0F;
        const float2 slope = strip ? float2(0.0F) : rotation(fastener.turn) * outward * metal::min(across / crown, 4.0F) * (-fastener.thickness / radius);
        return Fastened{
            held,
            float4(metal::mix(color.rgb, 1.0F, 0.35F * bubbles), metal::max(color.a, 0.12F * bubbles)),
            fastener.roughness,
            fastener.thickness * (strip ? 1.0F + 0.6F * bubbles : crown),
            slope,
            strip ? 0.0F : 1.0F
        };
    };
    return held > 0.0F ? laid() : Fastened{0.0F, float4(0.0F), 1.0F, 0.0F, float2(0.0F), 0.0F};
}

// --- [RIPS]

template <typename Rip, typename Path>
static inline auto ripped(const Rip rip, const uint row, const Path path, const float2 point, const float2 grain, const float fiber, const float texel, const uint field) -> Rip_place {
    struct Nearest {
        float squared;
        float aside;
        float side;
        float walked;
        float2 offset;
    };

    const float4 whole = path.read(uint2(rip_table_steps + rip_table_runs, row));
    const auto compared = [&](const float4 from, const float4 to, const Nearest held) {
        const float2 edge = to.xy - from.xy;
        const float2 reach = point - from.xy;
        const float span = metal::length_squared(edge);
        const float share = span > 0.0F ? metal::saturate(metal::dot(reach, edge) / span) : 0.0F;
        const float2 offset = reach - share * edge;
        const float squared = metal::length_squared(offset);
        const float turned = safe_div(wedge(edge, reach), metal::sqrt(span));
        const bool nearer = squared < held.squared * (1.0F - 0x1p-12F) || (squared <= held.squared * (1.0F + 0x1p-12F) && metal::abs(turned) > held.aside);
        return nearer && span > 0.0F ? Nearest{squared, metal::abs(turned), turned < 0.0F ? -1.0F : 1.0F, metal::mix(from.z, to.z, share), offset} : held;
    };
    const auto searched = [&](const uint run, const Nearest held) {
        const float4 bound = path.read(uint2(rip_table_steps + run, row));
        const float gap = metal::max(metal::distance(point, bound.xy) - bound.z, 0.0F);
        const auto walked = [&] {
            struct Walking {
                float4 last;
                Nearest nearest;
            };

            const uint first = run * rip_table_run;
            return fold(Steps<rip_table_run>(metal::min(uint(rip_table_run), rip_table_steps - 1U - first)), Walking{path.read(uint2(first, row)), held}, [&](const uint index, const Walking walking) {
                const float4 next = path.read(uint2(first + index + 1U, row));
                return Walking{next, compared(walking.last, next, walking.nearest)};
            }).nearest;
        };
        return gap * gap <= held.squared ? walked() : held;
    };
    const Nearest found = fold(Steps<rip_table_runs>(), Nearest{INFINITY, 0.0F, 1.0F, 0.0F, float2(0.0F)}, searched);

    const bool opened = rip.action == rip_action_opened;
    const float distance = metal::sqrt(found.squared);
    const float passed = metal::saturate(safe_div(found.walked, whole.x));
    const float gap = opened ? 0.5F * rip.opening * metal::sqrt((1.0F - passed) * (whole.z > 0.0F ? 4.0F * passed : 1.0F)) : 0.0F;
    const float inward = found.side * whole.y;
    const float edge = (opened ? distance - gap : -inward * distance) - fiber;
    const float uneven = metal::exp2(1.2F * roughened(point, 6.0F * metal::max(rip.core, texel), texel, branch(field, 0U)));
    const float slant = opened ? 0.5F + 0.5F * found.side : 1.0F;
    const float core = rip.core * uneven * slant + metal::abs(fiber);
    const auto split = [&] {
        const float2 along(metal::dot(point, grain), wedge(grain, point));
        const float patches = roughened(along / float2(4.0F, 1.0F), 2.0F * metal::max(rip.straying, rip.core), texel, branch(field, 1U));
        return share_below(rip.splitting, patches, texel / metal::max(rip.straying, rip.core));
    };
    const float remains = !opened && edge < 0.0F && rip.splitting > 0.0F ? split() : 0.0F;
    const float2 toward = safe_normalize(found.offset) * (opened ? 1.0F : -inward);
    return {
        remains > 0.0F ? metal::mix(edge, metal::abs(edge), remains) : edge,
        remains > 0.0F ? 1.0F : 1.0F - shape_coverage(core - edge, metal::max(texel, metal::abs(fiber))),
        toward,
        remains > 0.0F ? 0.45F : metal::mix(0.35F, 1.0F, metal::smoothstep(0.0F, metal::max(core, texel), edge)),
        rip.lift * (0.4F + 0.6F * slant) * uneven
    };
}

#endif
