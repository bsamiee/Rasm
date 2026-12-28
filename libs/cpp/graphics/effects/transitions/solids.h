#pragma once

#ifdef __METAL_VERSION__

#include "exposure.h"
#include "fronts.h"
#include "graphics/shading/primitives.h"
#include "scene.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Solid_hit {
    float3 normal = float3(0.0F);
    float near = -INFINITY;
    float far = INFINITY;
    float2 slant = float2(1.0F);
    uint face = 0U;

    auto cut(const Ray ray, const float3 plane, const float distance, const uint id) const -> Solid_hit {
        const float rate = metal::dot(plane, ray.direction);
        const float gap = distance - metal::dot(plane, ray.origin);
        const float inverse = rate != 0.0F ? 1.0F / rate : 0.0F;
        const float at = gap * inverse;
        const bool entered = rate < 0.0F && at > near;
        const bool left = rate > 0.0F && at < far;
        const bool missed = rate == 0.0F && gap < 0.0F;
        return {
            metal::select(normal, plane, bool3(entered)),
            metal::select(near, at, entered),
            metal::select(metal::select(far, at, left), -INFINITY, missed),
            metal::select(slant, float2(metal::abs(inverse)), bool2(entered, left)),
            metal::select(face, id, entered)
        };
    }

    auto between(const Ray ray, const float3 plane, const float2 distances, const uint2 faces) const -> Solid_hit {
        const float rate = metal::dot(plane, ray.direction);
        const float2 interval = float2(-distances.y, distances.x) - metal::dot(plane, ray.origin);
        const auto crossed = [&] {
            const float inverse = 1.0F / rate;
            const bool forward = rate > 0.0F;
            const float2 ends = (forward ? interval : interval.yx) * inverse;
            const bool closer = ends.x > near;
            return Solid_hit{
                closer ? (forward ? -plane : plane) : normal,
                metal::max(near, ends.x),
                metal::min(far, ends.y),
                metal::select(slant, float2(metal::abs(inverse)), bool2(closer, ends.y < far)),
                closer ? (forward ? faces.y : faces.x) : face
            };
        };
        return rate != 0.0F ? crossed() : interval.x > 0.0F || interval.y < 0.0F ? with<&Solid_hit::far>(*this, -INFINITY) : *this;
    }

    auto met() const -> bool { return far > near && near > 0.0F; }

    auto margin() const -> float { return (far - near) / (slant.x + slant.y); }

    auto closest() const -> float { return (near * slant.y + far * slant.x) / (slant.x + slant.y); }
};

struct Bounds_pass {
    float along;
    float radius;
    float margin;
    float sweep;
};

struct Solid_bounds {
    float3 center;
    float radius;
    float sweep = 0.0F;

    auto passed(const Ray ray) const -> Bounds_pass {
        const float3 offset = center - ray.origin;
        const float along = metal::dot(offset, ray.direction) / metal::length_squared(ray.direction);
        return {along, radius, radius - metal::distance(offset, along * ray.direction), sweep};
    }
};

template <typename Solid>
struct Traced {
    Solid solid;
    Solid_hit hit;
    float3 point;
};

struct Eye_ray {
    float2 point;
    float perspective;

    static auto clear_of(const float height, const float perspective) -> float {
        constexpr float nearest = 0.9F;
        return metal::min(perspective, nearest / metal::max(height, FLT_EPSILON));
    }

    static auto through(const Transition_location at, const float perspective, const float2 offset) -> Eye_ray { return {at.point() + offset * at.step(), perspective}; }

    static auto through(const effect_transition_scene& scene, const Transition_location at, const float height = 0.0F) -> Eye_ray {
        return through(at, clear_of(height, scene.camera.perspective / at.side), at.jitter);
    }

    auto at(const float height) const -> float3 { return float3(point * (1.0F - perspective * height), height); }

    auto rising() const -> float3 { return float3(-point * perspective, 1.0F); }

    auto falling(const float top) const -> Ray { return {at(1.0F / metal::max(perspective, 1.0F / top)), -rising()}; }

    auto toward() const -> float3 { return metal::normalize(rising()); }

    auto met(const float3 normal, const float3 place) const -> float3 { return at(safe_div(metal::dot(normal, place - float3(point, 0.0F)), metal::dot(normal, rising()))); }
};

struct Lamp {
    float3 direction;
    float radius;
    float depth;

    static auto of(const effect_transition_light& light, const float share = 1.0F) -> Lamp {
        const float3 direction = safe_normalize(light.direction.xyz);
        return {direction, metal::clamp(light.direction.w, 0.0F, metal::max(direction.z, 0.0F)), light.shadow * share};
    }

    static auto leaving(const effect_transition_light& light, const float progress) -> Lamp {
        constexpr float fading = 0.2F;
        return of(light, metal::smoothstep(0.0F, fading, 1.0F - progress));
    }

    auto travel(const float height) const -> float { return height / metal::max(direction.z, FLT_EPSILON); }

    auto slide(const float height) const -> float2 { return direction.xy * travel(height); }

    auto blur(const float distance, const float footprint) const -> float { return metal::max(distance, 0.0F) * radius + footprint; }

    auto reached(const Bounds_pass pass, const float footprint) const -> float { return pass.margin + blur(pass.along + pass.radius, footprint + pass.sweep); }

    auto shaded(const float margin, const float distance, const float footprint) const -> float { return depth * metal::smoothstep(-1.0F, 1.0F, margin / blur(distance, footprint)); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Place, typename Shown>
[[gnu::always_inline]] static inline auto printed(const Transition_location at, const float perspective, const Place place, const Shown shown) {
    const auto source = [&](const float2 offset) { return at.frame_uv(place(Eye_ray::through(at, perspective, offset))); };
    const float2 center = source(float2(0.0F));
    return shown(center, metal::float2x2(source(float2(1.0F, 0.0F)) - center, source(float2(0.0F, 1.0F)) - center));
}

static inline auto extent_along(const float2 heading, const float2 half_size) -> float2 { return float2(metal::dot(metal::abs(heading), half_size), metal::dot(metal::abs(heading.yx), half_size)); }

static inline auto place_at(const Ray ray, const float height) -> float2 { return ray.origin.xy + ray.direction.xy * safe_div(height - ray.origin.z, ray.direction.z); }

static inline auto sheet_ways(const float2 heading, const float3 along, const float3 across) -> metal::float2x3 {
    return metal::float2x3(heading.x * along - heading.y * across, heading.y * along + heading.x * across);
}

// --- [SOLIDS]

template <typename Solid, typename Walk>
[[gnu::always_inline]] static inline auto nearest(const Walk walk, const Ray ray) -> Traced<Solid> {
    const Traced<Solid> found = walk(Traced<Solid>{{}, {.near = INFINITY, .far = -INFINITY}, float3(0.0F)}, [&](const Solid solid, const Traced<Solid> held) {
        const Solid_hit hit = solid.bounds().passed(ray).margin >= 0.0F ? solid.cut(ray) : held.hit;
        return hit.met() && hit.near < held.hit.near ? Traced<Solid>{solid, hit, held.point} : held;
    });
    return {found.solid, found.hit, ray.origin + found.hit.near * ray.direction};
}

template <typename Walk>
[[gnu::always_inline]] static inline auto shaded(const Walk walk, const Lamp lamp, const float3 point, const float footprint) -> float {
    return walk(0.0F, [&](const auto solid, const float held) {
        const Ray ray{point, lamp.direction};
        const Bounds_pass pass = solid.bounds().passed(ray);
        const float farthest = pass.along + pass.radius;
        const auto cast = [&] {
            const Solid_hit hit = solid.cut(ray);
            const float distance = metal::clamp(hit.closest(), pass.along - pass.radius, farthest);
            const float hidden = metal::saturate(0.5F * solid.breadth(lamp.direction) / lamp.blur(distance, footprint + pass.sweep));
            return distance > 0.0F ? hidden * lamp.shaded(metal::min(hit.margin(), pass.margin), distance, footprint + pass.sweep) : 0.0F;
        };
        return farthest > 0.0F && lamp.reached(pass, footprint) > 0.0F ? metal::max(held, cast()) : held;
    });
}

template <typename Solid, typename Shown>
[[gnu::always_inline]] static inline auto printed(const Transition_location at, const float perspective, const Traced<Solid> found, const Shown shown) {
    return printed(at, perspective, [&](const Eye_ray eye) { return found.solid.source(eye.met(found.hit.normal, found.point), found.hit.face); }, shown);
}

template <typename Pictures>
[[gnu::always_inline]] static inline auto second_behind(
    const effect_transition_scene& scene, const Transition_location at, const float perspective, const float height, const Sheet_layer sheet, const float shade, const Pictures& pictures) -> float4 {
    const auto shown = [&](const float2 uv, const metal::float2x2 steps) { return pictures.second(uv + sheet.beyond, steps); };
    return bared(scene, at, printed(at, perspective, [&](const Eye_ray eye) { return eye.at(height).xy; }, shown), shade);
}

#endif
