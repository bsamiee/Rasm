#pragma once

#ifdef __METAL_VERSION__

#include "exposure.h"
#include "fronts.h"
#include "graphics/shading/primitives.h"
#include "scene.h"
#include "solids.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Panel {
    float3 origin;
    float3 along;
    float3 normal;
    float3 size;
    float2 heading;
    float home;
    float sense;

    auto across() const -> float2 { return float2(-heading.y, heading.x); }

    auto bounds() const -> Solid_bounds { return {origin + 0.5F * (size.x * along - size.z * normal), metal::length(float3(0.5F * size.x, size.y, 0.5F * size.z))}; }

    auto breadth(const float3 direction) const -> float { return size.z + metal::abs(metal::dot(normal, direction)) * size.x; }

    auto cut(const Ray ray) const -> Solid_hit {
        const Ray local{ray.origin - origin, ray.direction};
        return Solid_hit{}
            .between(local, normal, float2(0.0F, size.z), uint2(0U, 1U))
            .between(local, along, float2(size.x, 0.0F), uint2(1U))
            .between(local, float3(across(), 0.0F), float2(size.y), uint2(1U));
    }

    auto source(const float3 point, const uint) const -> float2 {
        const float3 offset = point - origin;
        return heading * (home + sense * metal::dot(offset, along)) + across() * metal::dot(offset.xy, across());
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Pictures>
[[gnu::always_inline]] static inline auto drawn(const effect_transition_scene& scene, const effect_transition_panels& settings, const Transition_location at, const Pictures pictures) -> float4 {
    const effect_transition_light& light = scene.light;
    const float3 heading(bearing(settings.angle), 0.0F);
    const float2 whole = extent_along(heading.xy, at.half_size());
    const Lamp lamp = Lamp::leaving(light, at.progress);
    const bool swinging = settings.swing > 0.0F;
    const float leaves = metal::clamp(metal::floor(settings.count), 1.0F, swinging ? 2.0F : float(effect_transition_limit_folds));
    const float3 size(2.0F * whole.x / leaves, whole.y, metal::max(scene.stock.thickness, at.step().y));
    const float2 bend = bearing(at.progress * metal::max(settings.swing, 0.5F * M_PI_F));
    const float deepest = swinging ? 0.0F : size.x * bend.y;
    const float stacked = whole.x + leaves * size.z * at.progress;
    const auto hinged = [&](const uint index) -> Panel {
        const float side = index == 0U && leaves > 1.0F ? -1.0F : 1.0F;
        const float3 outward = side * heading;
        return {outward * (whole.x + size.z * at.progress), float3(-outward.xy * bend.x, bend.y), float3(outward.xy * bend.y, bend.x), size, heading.xy, side * whole.x, -side};
    };
    const auto folded = [&](const uint index) -> Panel {
        const float rise = 2.0F * float(index & 1U) - 1.0F;
        const float start = stacked - (leaves - float(index)) * size.x * bend.x;
        return {
            float3(heading.xy * start, -0.5F * (1.0F + rise) * deepest),
            float3(heading.xy * bend.x, rise * bend.y),
            float3(-rise * heading.xy * bend.y, bend.x),
            size,
            heading.xy,
            float(index) * size.x - whole.x,
            1.0F
        };
    };
    const auto among = [&](const Ray ray, const float2 heights, const float widening) {
        const float2 places(metal::dot(place_at(ray, heights.x), heading.xy), metal::dot(place_at(ray, heights.y), heading.xy));
        const float2 reached = float2(metal::min(places.x, places.y), metal::max(places.x, places.y)) + float2(-1.0F, 1.0F) * (size.z + widening);
        const float2 ends = swinging ? float2(0.0F, leaves - 1.0F) : metal::clamp(metal::floor(leaves - (stacked - reached) / metal::max(size.x * bend.x, FLT_EPSILON)), 0.0F, leaves - 1.0F);
        return [&, ends](const auto initial, const auto step) {
            return fold(Steps<effect_transition_limit_folds>(ends.y - ends.x + 1.0F), initial, [&](const uint offset, const auto held) {
                const uint index = uint(ends.x) + offset;
                return step(swinging ? hinged(index) : folded(index), held);
            });
        };
    };
    const auto occluded = [&](const float3 point, const float3 normal) {
        const float3 start = point + normal * at.step().y;
        return shaded(among({start, lamp.direction}, float2(metal::min(start.z, 0.0F), 0.0F), lamp.travel(metal::max(-start.z, 0.0F)) * lamp.radius + at.step().y), lamp, start, at.step().y);
    };
    const Eye_ray sight = Eye_ray::through(scene, at, swinging ? size.x : 0.0F);
    const Ray falling = sight.falling(1.0F + size.x);
    const Traced<Panel> found = nearest<Panel>(among(falling, float2(-deepest - size.z, 0.0F), at.step().y), falling);
    const auto shown = [&] {
        const float valley = swinging ? 0.0F : metal::saturate(-found.point.z / size.x);
        const Sheet_view seen{
            .normal = found.hit.normal,
            .ways = sheet_ways(heading.xy, found.solid.sense * found.solid.along, float3(found.solid.across(), 0.0F)),
            .toward = sight.toward(),
            .reverse = found.hit.face != 0U,
            .opacity = 1.0F - left(scene.camera.dissolve, at.progress),
            .sun = 1.0F - occluded(found.point, found.hit.normal),
            .sky = 1.0F - light.shadow * valley
        };
        return printed(at, sight.perspective, found, [&](const float2 uv, const metal::float2x2 steps) { return sheet_layer(scene, at, uv, steps, seen, pictures); });
    };
    const Sheet_layer sheet = found.hit.met() ? shown() : Sheet_layer{};
    const auto opened = [&] {
        const float depth = settings.recede * (1.0F - at.progress) * (1.0F - at.progress);
        const float2 place = sight.at(-depth).xy;
        const auto second = [&](const float2 uv, const metal::float2x2 steps) { return pictures.second(uv + sheet.beyond, steps); };
        const float4 picture = metal::all(metal::abs(place) <= at.half_size()) ? printed(at, sight.perspective, [&](const Eye_ray eye) { return eye.at(-depth).xy; }, second) : scene.frame.surround;
        return bared(scene, at, picture, sheet.left * occluded(float3(place, -metal::max(depth, deepest)), float3(0.0F, 0.0F, 1.0F)));
    };
    return sheet.open() ? sheet.over(opened()) : sheet.color;
}

#endif
