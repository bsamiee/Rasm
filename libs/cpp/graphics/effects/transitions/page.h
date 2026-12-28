#pragma once

#ifdef __METAL_VERSION__

#include "exposure.h"
#include "fronts.h"
#include "graphics/shading/primitives.h"
#include "scene.h"
#include "solids.h"

// --- [TYPES] ---------------------------------------------------------------------------

enum class Page_part : uint { flap, outside, inside, flat };

struct Page_place {
    float2 source;
    float turn MEANING("Angle the paper has turned through there, half a turn once it lies on its face");
    bool holds;
};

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

    auto met(const Eye_ray eye, const Page_part part) const -> Page_place {
        const auto curled = [&](const float side) {
            const float3 place = curl(eye, side);
            return Page_place{rolled(place), turn(place), present(place.z) && reach(place.xy) <= line && inset(rolled(place)) >= 0.0F};
        };
        switch (part) {
        case Page_part::flap: {
            const float3 top = eye.at(2.0F * radius);
            return {over(top), M_PI_F, reach(top.xy) >= line && inset(over(top)) >= 0.0F};
        }
        case Page_part::outside:
            return curled(1.0F);
        case Page_part::inside:
            return curled(-1.0F);
        case Page_part::flat:
            return {eye.point, 0.0F, reach(eye.point) >= line};
        }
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
    const Page page = Page::of(settings, at);
    const Eye_ray sight = Eye_ray::through(scene, at, 2.0F * settings.radius);
    const auto shade = [&](const float standing) { return standing * page.cast(Lamp::leaving(light, at.progress), sight.point, light.ambient, at.step().y); };
    const auto laid = [&](const uint index, const Sheet_layer held) {
        const auto part = Page_part(index);
        const Page_place here = page.met(sight, part);
        const auto seen = [&]() -> Sheet_view {
            const float2 lean = bearing(here.turn);
            const float3 front(page.peel * lean.y, lean.x);
            const bool reverse = part < Page_part::inside;
            return {
                .normal = reverse ? -front : front,
                .ways = sheet_ways(page.peel, float3(page.peel * lean.x, -lean.y), float3(-page.peel.y, page.peel.x, 0.0F)),
                .toward = sight.toward(),
                .reverse = reverse,
                .opacity = 1.0F - left(scene.camera.dissolve, at.progress),
                .sky = part == Page_part::inside ? 1.0F - 0.5F * light.shadow : 1.0F,
                .shade = part == Page_part::flat ? shade(held.left) : 0.0F
            };
        };
        const auto source = [&](const Eye_ray eye) {
            const float2 near = page.met(eye, part).source;
            return present(near.x) ? near : here.source;
        };
        const auto shown = [&] { return printed(at, sight.perspective, source, [&](const float2 uv, const metal::float2x2 steps) { return sheet_layer(scene, at, uv, steps, seen(), pictures); }); };
        return here.holds ? held.over(shown()) : held;
    };
    const Sheet_layer sheet = fold(Steps<4U>(), Sheet_layer{}, laid, [](const Sheet_layer held) { return held.open(); });
    const auto behind = [&] {
        const auto second = [&](const float2 uv, const metal::float2x2 steps) { return pictures.second(uv + sheet.beyond, steps); };
        return bared(scene, at, printed(at, sight.perspective, [](const Eye_ray eye) { return eye.point; }, second), shade(sheet.left));
    };
    return sheet.open() ? sheet.over(behind()) : sheet.color;
}

#endif
