#include <metal_stdlib>

#include "graphics/imaging/analysis/structure_tensor.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#include "marks.h"
#include "measures.h"
#include "view.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Moments {
    float weight;
    float3 mean;
    float3 spread;
    float2 rise;

    auto with(const float3 place, const float share) const -> Moments { return {weight + share, mean + share * place, spread + share * place.xxy * place.xyy, rise + share * place.z * place.xy}; }

    auto slope() const -> float2 {
        constexpr float least = 1e-4F;
        const float3 middle = mean / weight;
        const float3 centered = spread / weight - middle.xxy * middle.xyy;
        const float loosened = least * (centered.x + centered.z);
        const metal::float2x2 inverted(float2(centered.z + loosened, -centered.y), float2(-centered.y, centered.x + loosened));
        return safe_div(inverted * (rise / weight - middle.z * middle.xy), float2(metal::determinant(inverted)));
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto turn_about(const float3 direction, const float3 axis, const float3 start) -> float {
    const float2 turned(metal::dot(direction, start), metal::dot(direction, metal::cross(axis, start)));
    return present(math_tau * metal::fract(metal::precise::atan2(turned.y, turned.x) / math_tau), metal::length_squared(turned) > FLT_EPSILON);
}

// --- [CURVATURE]

struct Bend {
    float strength;
    float3 direction;
};

inline auto curvature(const thread graphics::viewport::Surfaces<graphics::viewport::View>& surfaces, const uint2 pixel, const graphics::viewport::Surface center, const float reach) -> Bend {
    constexpr uint around = 8U;
    constexpr float least = 1e-4F;

    struct Fitted {
        float3 spread;
        float3 bent;
    };

    const thread graphics::viewport::View& view = surfaces.view;
    const metal::float3x3 frame = graphics::shading::basis(center.normal);
    const float2 here = graphics::shading::sample_position(pixel);
    const float span = metal::max(reach, view.texel(center.position));
    const Fitted sum = fold(Steps<around>(), Fitted{float3(0.0F), float3(0.0F)}, [&](const uint index, const Fitted held) {
        const float turn = float(index) * (2.0F / float(around));
        const float2 moved = view.pixel(center.position + span * (metal::cospi(turn) * frame[0] + metal::sinpi(turn) * frame[1])) - here;
        const float stretch = metal::max(1.0F / metal::length(moved), 1.0F);
        const float2 at = here + stretch * moved;
        const auto joined = [&] {
            const graphics::viewport::Surface other = surfaces.at(uint2(at));
            const float3 way = other.position - center.position;
            const float2 offset = (way * frame).xy;
            const float2 turned = (other.normal * frame).xy;
            const float farthest = 2.0F * stretch * span;
            const bool same = metal::all(viewport_identity_packed(other.identity) == viewport_identity_packed(center.identity)) && metal::length_squared(way) < farthest * farthest
                              && metal::dot(other.normal, center.normal) > 0.0F;
            const float weight = same ? other.coverage : 0.0F;
            return Fitted{held.spread + weight * offset.xxy * offset.xyy, held.bent + weight * float3(offset.x * turned.x, offset.y * turned.x + offset.x * turned.y, offset.y * turned.y)};
        };
        return graphics::shading::inside_extent(at, surfaces.extent()) ? joined() : held;
    });
    const float whole = sum.spread.x + sum.spread.z;
    const float2 own = sum.spread.xz + least * metal::max(whole, FLT_EPSILON * span * span);
    const float2 single = sum.bent.xz / own;
    const float2 crossed = sum.spread.y / own;
    const float twist = (sum.bent.y - sum.spread.y * (single.x + single.y)) / (own.x + own.y - sum.spread.y * (crossed.x + crossed.y));
    const float2 straight = single - twist * crossed;
    const float middle = 0.5F * (straight.x + straight.y);
    const float2 turn(0.5F * (straight.x - straight.y), twist);
    const float2 along = Orientation::of(metal::copysign(1.0F, middle) * turn).along;
    return {present(middle + metal::copysign(metal::length(turn), middle), whole > 0.0F), frame * float3(along, 0.0F)};
}

// --- [LIGHT]

inline auto received(constant shading_light* const lamps, const uint count, const float3 point, const float3 normal, const float3 ground, const float aspect) -> float {
    const auto level = [&](const float3 direction) { return safe_normalize(direction - metal::dot(direction, ground) * ground); };
    const float3 downhill = level(normal);
    return fold(Steps<shading_most_lamps>(count), 0.0F, [&](const uint index, const float held) {
        const graphics::shading::Light lamp{lamps[index]};
        const float3 heading = level(float3(lamp.held.center) - float(!lamp.distant()) * point);
        const bool directed = metal::any(ground != 0.0F) && metal::any(downhill != 0.0F) && metal::any(heading != 0.0F);
        const float weight = directed ? metal::mix(aspect, 1.0F, metal::abs(metal::dot(downhill, heading))) : 1.0F;
        return held + weight * luminance(lamp.irradiance(point, normal));
    });
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void viewport_bending(
    const metal::texture2d<float, metal::access::write> form [[texture(0)]], const graphics::viewport::Surface_textures given, const constant viewport_marks& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const graphics::viewport::Surfaces<graphics::viewport::View> surfaces = given.surfaces(settings.camera);
    const graphics::viewport::Surface surface = surfaces.at(pixel);
    const auto drawn = [&] {
        const float3 axis(settings.axis);
        const float3 tangent = axis - surface.normal * metal::dot(surface.normal, axis);
        const float3 direction = metal::length_squared(tangent) > FLT_EPSILON ? tangent : curvature(surfaces, pixel, surface, settings.neighborhood).direction;
        const float3 across = metal::cross(surface.normal, direction);
        const float2 rise = across * surfaces.view.steps(surface);
        const float2 along = safe_normalize(float2(rise.y, -rise.x));
        const float pitch = settings.unit / surfaces.view.texel(surface.position);
        const float density = metal::max(1.0F, settings.least / settings.pixel) / metal::max(pitch, 1.0F);
        return float4(structure_along(along), metal::min(density, 1.0F));
    };
    form.write(surface.coverage > 0.0F ? drawn() : float4(0.0F), pixel);
}

[[kernel]] void viewport_measured(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const graphics::viewport::Surface_textures given,
    const metal::texture2d<float, metal::access::read> scene_positions [[texture(5)]],
    const metal::texture2d<float, metal::access::read> scene_depths [[texture(6)]],
    const constant viewport_measure& settings [[buffer(0)]],
    constant shading_light* const lamps [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const viewport_measure measure = settings;
    const graphics::viewport::Surfaces<graphics::viewport::View> surfaces = given.surfaces(measure.camera);
    const graphics::viewport::Surface surface = surfaces.at(pixel);
    const float3 axis(measure.axis);
    const float depth = surfaces.view.distance(surface.position);
    const auto behind = [&] {
        const float placed = graphics::viewport::Surfaces<graphics::viewport::View>{surfaces.view, scene_positions, {}, {}, {}}.distance(int2(pixel));
        const float coded = graphics::viewport::Surfaces<graphics::viewport::View>{surfaces.view, {}, {}, {}, scene_depths}.distance(int2(pixel));
        return depth - metal::min(placed, coded);
    };
    const auto beyond = [&](const float gap) { return present(gap, gap > measure.tolerance); };
    const auto lit = [&] {
        const auto light = [&](const float3 normal, const float aspect) { return measure.ambient + received(lamps, measure.lamps, surface.position, normal, axis, aspect); };
        const float held = light(surface.normal, measure.aspect);
        return metal::any(axis != 0.0F) ? safe_div(held, light(axis, 1.0F), float(NAN)) : held;
    };
    const auto read = [&] {
        switch (measure.reading) {
        case viewport_reading_angle:
            return graphics::viewport::angle_between(surface.normal, axis);
        case viewport_reading_heading:
            return turn_about(surface.normal, axis, float3(measure.north));
        case viewport_reading_reflection:
            return graphics::viewport::angle_between(metal::reflect(-surface.eye, surface.normal), axis);
        case viewport_reading_height:
            return metal::dot(surface.position - float3(measure.origin), axis);
        case viewport_reading_depth:
            return depth;
        case viewport_reading_hidden:
            return beyond(behind());
        case viewport_reading_seen:
            return present(depth, behind() <= measure.tolerance);
        case viewport_reading_curvature:
            return curvature(surfaces, pixel, surface, measure.reach).strength;
        case viewport_reading_light:
            return lit();
        }
    };
    output.write(surface.coverage > 0.0F ? float4(read(), surface.coverage, 0.0F, 1.0F) : float4(0.0F), pixel);
}

[[kernel]] void viewport_normals_fitted(
    const metal::texture2d<float, metal::access::write> output [[texture(0)]], const graphics::viewport::Surface_textures given, const constant viewport_normal_fit& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const graphics::viewport::Surfaces<graphics::viewport::View> surfaces = given.surfaces(settings.camera);
    const thread graphics::viewport::View& view = surfaces.view;
    const float4 center = surfaces.place(int2(pixel));
    const float3 stored = sampled_normal(given.normals, pixel);
    const auto fitted = [&] {
        constexpr float least = 1.5F;
        const float2 here = graphics::shading::sample_position(pixel);
        const uint2 name = surfaces.named(pixel);
        const metal::float3x3 frame = graphics::shading::basis(-view.ray(here).direction, view.right);
        const float texel = view.texel(center.xyz);
        const float radius = metal::max(settings.reach / texel, least);
        const float reach = radius * texel;
        const Steps<viewport_normal_most_samples> samples(settings.samples);
        const Moments around = fold(samples, Moments{1.0F, float3(0.0F), float3(0.0F), float2(0.0F)}, [&](const uint index, const Moments held) {
            const float2 offset = radius * fibonacci_point(index, samples.count).disc();
            const int2 at = int2(metal::floor(here + offset));
            const float4 found = surfaces.place(at);
            const float3 way = found.xyz - center.xyz;
            const float near = metal::max(1.0F - metal::length_squared(way) / (reach * reach), 0.0F);
            const bool same = graphics::shading::covered(found) && metal::all(surfaces.named(uint2(at)) == name);
            return same ? held.with(way * frame, near * metal::saturate(found.w)) : held;
        });
        return frame * safe_normalize(float3(-around.slope(), 1.0F));
    };
    const float3 normal = metal::any(stored != 0.0F) ? stored : graphics::shading::covered(center) ? fitted() : float3(0.0F);
    output.write(float4(normal, 0.0F), pixel);
}
