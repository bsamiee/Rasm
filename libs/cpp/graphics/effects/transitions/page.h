#pragma once

#ifdef __METAL_VERSION__

#include "exposure.h"
#include "graphics/shading/primitives.h"
#include "scene.h"
#include "solids.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Page {
    float2 whole;
    float2 origin;
    float2 peel;
    float first;
    float line;
    float radius;

    static auto of(const effect_transition_page& settings, const Transition_location at) -> Page {
        const float2 whole = at.half_size();
        const float2 origin = (2.0F * settings.corner - 1.0F) * whole;
        const float2 peel = rotation(settings.angle) * (metal::any(origin != 0.0F) ? metal::normalize(-origin) : float2(1.0F, 0.0F));
        const float middle = metal::dot(-origin, peel);
        const float spread = metal::dot(whole, metal::abs(peel));
        return {whole, origin, peel, middle - spread, metal::mix(middle - spread, middle + spread + M_PI_F * settings.radius, at.progress), settings.radius};
    }

    auto reach(const float2 place) const -> float { return metal::dot(place - origin, peel); }

    auto laid(const float along, const float2 place) const -> float2 { return place + peel * (along - reach(place)); }

    auto inset(const float2 source) const -> float { return metal::min(whole.x - metal::abs(source.x), whole.y - metal::abs(source.y)); }

    auto turn(const float3 place) const -> float { return metal::precise::atan2(line - reach(place.xy), radius - place.z); }

    auto over(const float3 place) const -> float2 { return laid(2.0F * line - M_PI_F * radius - reach(place.xy), place.xy); }

    auto rolled(const float3 place) const -> float2 { return laid(line - radius * metal::max(turn(place), 0.0F), place.xy); }

    auto curl(const Eye_ray eye, const float side) const -> float3 {
        const float2 start(reach(eye.point) - line, -radius);
        const float2 rate(metal::dot(eye.rising().xy, peel), 1.0F);
        const float a = metal::length_squared(rate);
        const float b = metal::dot(start, rate);
        return eye.at((side * metal::sqrt(b * b - a * (metal::length_squared(start) - radius * radius)) - b) / a);
    }

    auto cast(const Lamp lamp, const float2 place, const float ambient, const float footprint) const -> float {
        const float distance = line - reach(place);
        const float height = 2.0F * radius;
        const float2 slide = lamp.slide(height);
        const float slope = metal::dot(slide, peel) / height;
        const float3 crossed(place + slide, height);
        const float flap = metal::min(inset(over(crossed)), reach(crossed.xy) - line);
        const float beside = inset(rolled(float3(laid(line - radius, place), radius)));
        const float roll = metal::min(radius - metal::abs(slope * radius - distance) * metal::rsqrt(1.0F + slope * slope), beside);
        const float direct = metal::max(lamp.shaded(flap, lamp.travel(height), footprint), lamp.shaded(roll, lamp.travel(radius), footprint));
        const float2 edges = distance + float2(metal::max(line - M_PI_F * radius - first, 0.0F), 0.0F);
        const float2 risen = edges * metal::rsqrt(edges * edges + height * height);
        const float around = metal::max(0.5F * (risen.x - risen.y), radius * radius / (distance * distance + radius * radius));
        const float present_roll = ramp(line - first, radius) * metal::smoothstep(0.0F, radius, beside + radius);
        return metal::mix(direct, lamp.depth * present_roll * around, ambient);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Pictures>
[[gnu::always_inline]] static inline auto drawn(const effect_transition_scene& scene, const effect_transition_page& settings, const Transition_location at, const Pictures pictures) -> float4 {
    const effect_transition_light& light = scene.light;
    const effect_transition_stock& stock = scene.stock;
    const Page page = Page::of(settings, at);
    const Lamp lamp = Lamp::leaving(light, at.progress);
    const Eye_ray sight = Eye_ray::through(scene, at, 2.0F * settings.radius);
    const float3 top = sight.at(2.0F * settings.radius);
    const float3 upper = page.curl(sight, 1.0F);
    const float3 lower = page.curl(sight, -1.0F);
    const auto flat = [&](const auto picture) {
        return dimmed(printed(at, sight.perspective, [](const Eye_ray eye) { return eye.point; }, picture), page.cast(lamp, sight.point, light.ambient, at.step().y));
    };
    const auto turned_over = [&] {
        const float4 print = printed(at, sight.perspective, [&](const Eye_ray eye) { return page.over(eye.at(2.0F * settings.radius)); }, pictures.first);
        return lit(scene, backed(print, stock.back), float3(0.0F, 0.0F, 1.0F), sight.toward(), 1.0F, 1.0F);
    };
    const auto shaped = [&](const float3 place, const float side) {
        const float turn = page.turn(place);
        const float3 outward = -side * float3(page.peel * metal::sin(turn), metal::cos(turn));
        const auto met = [&](const Eye_ray eye) {
            const float3 near = page.curl(eye, side);
            return page.rolled(present(near.z) ? near : place);
        };
        const float4 print = printed(at, sight.perspective, met, pictures.first);
        return lit(scene, side > 0.0F ? backed(print, stock.back) : print, outward, sight.toward(), 1.0F, side > 0.0F ? 1.0F : 1.0F - 0.5F * light.shadow);
    };
    const auto held = [&](const float3 place) { return present(place.z) && page.reach(place.xy) <= page.line && page.inset(page.rolled(place)) >= 0.0F; };
    return page.reach(top.xy) >= page.line && page.inset(page.over(top)) >= 0.0F ? turned_over()
           : held(upper)                                                         ? shaped(upper, 1.0F)
           : held(lower)                                                         ? shaped(lower, -1.0F)
           : page.reach(sight.point) >= page.line                                ? flat(pictures.first)
                                                                                 : flat(pictures.second);
}

#endif
