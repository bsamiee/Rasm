#include <metal_stdlib>

#include "graphics/imaging/analysis/stripes.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/strokes.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"

#include "marks.h"
#include "view.h"

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto whole_power(const uint base, const uint exponent) -> uint {
    constexpr uint bits = 7U;
    return fold(Steps<bits>(), uint2(1U, base), [&](const uint bit, const uint2 held) { return uint2((exponent >> bit & 1U) != 0U ? held.x * held.y : held.x, held.y * held.y); }).x;
}

template <typename Plate>
inline auto held_apart(const float2 point, const metal::float2x2 step, const viewport_marks& marks, const Plate plate) -> float4 {
    const float2 squares(metal::length_squared(step[0]) + metal::length_squared(step[1]), 2.0F * metal::abs(metal::determinant(step)));
    const float2 sides = metal::sqrt(metal::max(float2(squares.x + squares.y, squares.x - squares.y), 0.0F));
    const float wide = 0.5F * (sides.x + sides.y);
    const float pixel = metal::max(0.5F * (sides.x - sides.y), marks.aspect * wide);
    const float ratio = metal::max(marks.growth, 2.0F);
    const float level = metal::clamp(metal::log2(metal::max(marks.least / marks.pixel * pixel / marks.unit, FLT_MIN)) / metal::log2(ratio), 0.0F, metal::floor(marks.steps));
    const auto drawn = [&](const float held) {
        const float grown = metal::powr(ratio, held);
        const metal::float2x2 across = step * (1.0F / (marks.unit * grown));
        const float reach = metal::length(across[0]) + metal::length(across[1]);
        const float spread = metal::max(safe_div(marks.softness, reach, 1.0F), 1.0F);
        return plate(point / (marks.unit * grown), across * spread, grown, whole_power(uint(ratio), uint(marks.steps - held)));
    };
    const float finer = metal::floor(level);
    const float share = metal::smoothstep(0.0F, 1.0F, level - finer);
    const float4 fine = drawn(finer);
    return share > 0.0F ? metal::mix(fine, drawn(finer + 1.0F), share) : fine;
}

inline auto marked(const viewport_marks& marks,
    constant viewport_mark* const rows,
    constant viewport_plane* const cuts,
    constant shading_hatch_start* const starts,
    const graphics::viewport::Surface surface,
    const metal::float2x3 steps,
    const uint2 pixel,
    const float darkness,
    const metal::texture2d<float, metal::access::read> stripes,
    const metal::texture2d<float, metal::access::read> waves,
    const float2 texel,
    const uint2 indices,
    const float period,
    const float4 under) -> float4 {
    const bool cut = marks.paper == viewport_paper_cut && surface.identity.cut > 0U && surface.identity.cut <= indices.y;
    const viewport_plane sheet = cut ? viewport_plane(cuts[surface.identity.cut - 1U]) : marks.frame;
    const metal::float3x3 frame(float3(sheet.across), float3(sheet.up), sheet.normal());
    const float3 normal = surface.normal * metal::float3x3(float3(marks.frame.across), float3(marks.frame.up), marks.frame.normal());
    const bool model = !cut && (marks.paper == viewport_paper_model || marks.paper == viewport_paper_cut);
    const auto placed = [&](const uint axis) {
        const viewport_facing facing = axis < 2U ? viewport_facing_side : normal.z < 0.0F ? viewport_facing_down : viewport_facing_up;
        const auto project = [&](const float3 way) {
            const float3 held = way * frame;
            return !model ? held.xy : axis == 0U ? held.yz : axis == 1U ? held.xz : held.xy;
        };
        const bool screen = marks.paper == viewport_paper_screen;
        const float2 point = screen ? marks.pixel * graphics::shading::sample_position(pixel) * float2(1.0F, -1.0F) : project(surface.position - float3(sheet.origin));
        const metal::float2x2 step = screen ? metal::float2x2(float2(marks.pixel, 0.0F), float2(0.0F, -marks.pixel)) : metal::float2x2(project(steps[0]), project(steps[1]));
        const uint side = cut ? 2U + surface.identity.cut : model ? axis : 2U;
        return fold(Steps<viewport_most_marks>(marks.paper == viewport_paper_surface ? 1U : marks.count), under, [&](const uint offset, const float4 held) {
            const uint index = indices.x + offset;
            const constant viewport_mark& mark = rows[index];
            const bool chosen = (mark.material == viewport_every_surface || mark.material == surface.identity.material) && (mark.cut == viewport_every_surface || mark.cut == surface.identity.cut)
                                && (mark.facing == viewport_facing_any || mark.facing == facing);
            const auto inked = [&](const float2 place, const metal::float2x2 span) {
                return held_apart(place, span, marks, [&](const float2 at, const metal::float2x2 across, const float grown, const uint parts) {
                    return premultiply(float4(mark.ink),
                        hatch_coverage(with<&shading_hatch_family::pen>(mark.family, mark.family.pen / marks.pixel),
                            at,
                            across,
                            darkness,
                            branch(marks.seed, index),
                            hatch_grown(starts[side * marks.count + index], grown, parts)));
                });
            };
            const auto own = [&] {
                const viewport_plane plane = cuts[mark.sheet - 1U];
                const metal::float2x3 axes(float3(plane.across), float3(plane.up));
                return inked(plane.place(surface.position), metal::float2x2(steps[0] * axes, steps[1] * axes));
            };
            const auto followed = [&] {
                const Ruled_place place = solved_rows(stripes, waves, graphics::shading::sample_position(pixel) * texel, texel, 0.0F).place;
                const shading_hatch_family family = with<&shading_hatch_family::angle, &shading_hatch_family::pen>(mark.family, 0.0F, mark.family.pen / marks.pixel);
                const float2 scale(period, family.spacing);
                const metal::float2x2 span(scale * float2(place.along.x, place.across.x), scale * float2(place.along.y, place.across.y));
                const float spread = metal::max(1.0F, safe_div(marks.softness, metal::length(span[0]) + metal::length(span[1]), 1.0F));
                return premultiply(float4(mark.ink), hatch_coverage(family, place.cell * scale, span * spread, darkness, branch(marks.seed, index)));
            };
            return chosen ? source_over(held, mark.sheet > 0U ? own() : marks.paper == viewport_paper_surface ? followed() : inked(point, step)) : held;
        });
    };
    return graphics::viewport::facing_planes(normal, marks.sharpness, placed);
}

inline auto faded(const float reach, const float distance) -> float {
    constexpr float start = 0.4F;
    return reach <= 0.0F ? 0.0F : metal::isfinite(reach) ? 1.0F - metal::smoothstep(start * reach, reach, distance) : 1.0F;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void viewport_marked(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const graphics::viewport::Surface_textures given,
    const metal::texture2d<float, metal::access::read> tone [[texture(5)]],
    const metal::texture2d<float, metal::access::read> stripes [[texture(6)]],
    const metal::texture2d<float, metal::access::read> waves [[texture(7)]],
    const metal::texture2d<float, metal::access::read> prior [[texture(8)]],
    const constant viewport_marks& settings [[buffer(0)]],
    constant viewport_mark* const rows [[buffer(1)]],
    constant viewport_plane* const cuts [[buffer(2)]],
    constant shading_hatch_start* const starts [[buffer(3)]],
    const constant uint2& indices [[buffer(4)]],
    const constant float& period [[buffer(5)]]) {
    const uint2 pixel = grid_position();
    const viewport_marks marks = settings;
    const graphics::viewport::Surfaces<graphics::viewport::View> surfaces = given.surfaces(marks.camera);
    const thread graphics::viewport::View& view = surfaces.view;
    const bool grounded = marks.paper == viewport_paper_ground;
    const auto ground = [&] {
        const Ray ray = view.ray(graphics::shading::sample_position(pixel));
        const float way = marks.frame.hit(ray);
        const float3 point = ray.origin + way * ray.direction;
        const float3 normal = marks.frame.normal();
        const bool shown = way > 0.0F && metal::isfinite(way) && view.distance(point) <= surfaces.distance(int2(pixel));
        return graphics::viewport::Surface{point, metal::faceforward(normal, ray.direction, normal), -ray.direction, float(shown), viewport_identity{}};
    };
    const graphics::viewport::Surface surface = grounded ? ground() : surfaces.at(pixel);
    const auto darkness = [&] {
        const float held = luminance(clamped(tone, int2(pixel)), float3(marks.weights));
        const float share = metal::saturate(safe_div(held - marks.tone[0], marks.tone[1] - marks.tone[0], float(held >= marks.tone[1])));
        return present(marks.gamma == 1.0F ? share : 1.0F - metal::powr(1.0F - share, 1.0F / marks.gamma), present(held));
    };
    const float dark = metal::is_null_texture(tone) ? 1.0F : darkness();
    const auto drawn = [&] {
        const float4 under = read_or(prior, pixel, premultiply(float4(marks.ground)));
        const float4 inside = marked(marks, rows, cuts, starts, surface, view.steps(surface), pixel, dark, stripes, waves, 1.0F / float2(texture_extent(output)), indices, period, under);
        const int2 last = int2(surfaces.extent()) - 1;
        const int rim = view.pixels(marks.outline_width, marks.pixel);
        const auto open = [&](const int2 way) { return 1.0F - metal::saturate(surfaces.place(metal::clamp(int2(pixel) + rim * way, int2(0), last)).w); };
        const auto edge = [&] { return metal::max(metal::max(open(int2(1, 0)), open(int2(-1, 0))), metal::max(open(int2(0, 1)), open(int2(0, -1)))); };
        const float4 layer = marks.outline_width > 0.0F && !grounded ? source_over(inside, premultiply(float4(marks.outline), edge())) : inside;
        return marks.paper == viewport_paper_surface && indices.x + 1U < marks.count ? inside : layer * (surface.coverage * faded(marks.reach, view.distance(surface.position)));
    };
    output.write(surface.coverage > 0.0F && present(dark) ? drawn() : float4(0.0F), pixel);
}
