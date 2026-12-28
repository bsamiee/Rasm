#pragma once

#ifdef __METAL_VERSION__

#include "exposure.h"
#include "fronts.h"
#include "graphics/imaging/camera/aperture.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/lobes.h"
#include "scene.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Camera_sight {
    float2 uv;
    metal::float2x2 steps;
    float covered;
    float met = 1.0F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Pictures>
[[gnu::always_inline]] static inline auto sighted(const effect_transition_camera& camera, const Transition_location at, const bool incoming, const Pictures& pictures) -> Camera_sight {
    const float middle = at.excursion();
    const float phase = at.progress - float(incoming);
    const float2 meters = at.meters();
    const float unit = at.side / metal::min(at.extent.x, at.extent.y);
    const float blur = camera.defocus * middle;
    const float2 opening = blur > 0.0F ? iris_point(camera.iris, at.lens) * blur / meters : float2(0.0F);
    const float pitch = metal::max(camera.mosaic * effect_transition_stepped(middle, camera.mosaic_steps) / unit, 0.0F);
    const float2 pixel = at.uv * at.extent;
    const float2 place = pitch > at.pixel.x ? (metal::floor(pixel / pitch) + 0.5F) * pitch / at.extent : at.uv;
    const float width = metal::max3(at.pixel.x, pitch, blur / unit * at.spread * metal::sqrt(M_PI_F));
    const float scale = metal::exp2(-camera.zoom * phase);
    const metal::float2x2 turned = scale * rotation(-camera.roll * phase);
    const float2 center(camera.center);
    const float2 arm = turned * ((place - center) * at.extent) / at.extent + center + float2(camera.travel) * phase + opening;
    const bool mirrored = camera.border == effect_transition_border_mirrored;
    const float2 shown = mirrored ? 1.0F - metal::abs(2.0F * metal::fract(0.5F * arm) - 1.0F) : metal::saturate(arm);
    const metal::float2x2 steps(turned[0] * width / at.extent, turned[1] * width / at.extent);
    const float covered = framed(mirrored ? at.uv : arm, at.extent / at.pixel / (mirrored ? 1.0F : scale));
    const auto marched = [&] {
        constexpr uint most = effect_transition_limit_steps;
        const uint depths = metal::clamp(camera.steps, 1U, most);
        const float step = 1.0F / float(depths);
        const auto displaced = [&](const float depth) { return shown + float2(camera.parallax) / meters * phase * (1.0F - depth); };
        const auto visited = [&](const uint index, const float4 held) {
            const float depth = metal::min(1.0F, float(index) * step);
            const float2 reached = displaced(depth);
            const float stored = metal::all(reached == metal::saturate(reached)) ? pictures.depth(reached, incoming) : -1.0F;
            const bool valid = stored >= 0.0F && stored <= 1.0F;
            const float gap = valid ? stored - depth : 0.0F;
            const bool hit = valid && gap <= 0.0F && gap >= -2.0F * step;
            const float back = held.w > 0.0F && hit ? step * gap / (held.w - gap) : 0.0F;
            return hit ? float4(displaced(depth + back), 1.0F, gap) : float4(shown, 0.0F, gap);
        };
        return fold(Steps<most + 1U>(depths + 1U), float4(shown, 0.0F, 0.0F), visited, [](const float4 held) { return held.z == 0.0F; });
    };
    const float4 found = metal::any(float2(camera.parallax) != 0.0F) ? marched() : float4(shown, 1.0F, 0.0F);
    return {found.xy, steps, covered, found.z};
}

template <typename Pictures>
[[gnu::always_inline]] static inline auto flat_picture(
    const effect_transition_scene& scene, const Transition_location at, const Camera_sight first, const Camera_sight second, const thread Fronts& fronts, const Pictures& pictures) -> float4 {
    struct Passage {
        float lag;
        float bend;
        float4 color;
    };

    const bool fronted = scene.front_count > 0U;
    const uint last = metal::min(scene.front_count, uint(effect_transition_limit_fronts)) - uint(fronted);
    const effect_transition_front& opener = scene.fronts[last];
    const effect_transition_light& light = scene.light;
    const float2 ease(scene.timing.ease);
    const float4 times = fronts.times(at.progress);
    const float2 heading = fronts.heading();
    const auto state = [&](const uint index, const float lag) { return Front_state::at(scene.fronts[index], times - lag, fronts.footprint, ease); };
    const auto passing = [&](const uint index, const Passage held) {
        const effect_transition_front& front = scene.fronts[index];
        const float lag = held.lag + front.lag;
        const Front_state now = state(index, lag);
        return Passage{lag, held.bend + now.light * front.refraction, now.marked(front, metal::max(now.singed, now.changed), fronts.grained[index], held.color)};
    };
    const Passage before = fold(Steps<effect_transition_limit_fronts>(last), Passage{0.0F, 0.0F, float4(0.0F)}, passing);
    const float lag = before.lag + opener.lag;
    const Front_state opening = fronted ? state(last, lag) : Front_state{0.0F, 0.0F, 0.0F, 0.0F};
    const float share = opening.changed;
    const auto refracted = [&](const auto picture, const Camera_sight sight, const float time, const float bend) {
        const float2 place = fronted ? flowed(scene.flow, with<&Transition_location::uv>(at, sight.uv), fronts.travel, time) : sight.uv;
        const float4 color = picture(place + at.shares(heading * bend), sight.steps);
        return bend != 0.0F ? color * metal::min(1.0F, safe_div(picture(place, sight.steps).a, color.a)) : color;
    };
    const bool relieved = fronted && opener.relief > 0.0F;
    const auto raised = [&](const float4 color) {
        const float slope = opener.relief * fronts.speed / opener.ahead;
        const float fall = opening.bevel;
        const float3 normal = metal::normalize(float3(-heading * (slope * fall), metal::sqrt(metal::saturate(1.0F - fall * fall)) + FLT_EPSILON));
        return lit(scene, color, normal, float3(0.0F, 0.0F, 1.0F), 1.0F, 1.0F);
    };
    const auto shaded = [&](const float4 color) {
        const float passed = metal::dot(times - lag, float4(1.0F / 4.0F));
        const float reach = opener.relief * metal::max(metal::dot(light.direction.xy, heading) / light.direction.z, 0.0F);
        const float penumbra = opener.relief * (light.direction.w + light.ambient) + at.step().y;
        return dimmed(color, light.shadow * metal::saturate(0.5F + (reach - safe_div(passed, fronts.speed, INFINITY)) / penumbra));
    };
    const auto held = [&] {
        const float4 seen = refracted(pictures.first, first, share, before.bend);
        const float4 color = fold(Steps<effect_transition_limit_fronts>(last), Passage{0.0F, 0.0F, seen}, passing).color;
        return relieved && opening.bevel > 0.0F ? raised(color) : color;
    };
    const auto opened = [&] {
        const float4 color = refracted(pictures.second, second, share - 1.0F, opening.light * opener.refraction);
        return relieved ? shaded(color) : color;
    };
    const effect_transition_dissolve& dissolve = scene.camera.dissolve;
    const float2 shares = float2((1.0F - share) * (1.0F - left(dissolve, at.progress)), 1.0F - (1.0F - share) * (1.0F - arrived(dissolve, at.progress, 0.0F)));
    const float2 covered = float2(first.covered, second.covered) * (first.met == second.met ? float2(1.0F) : float2(first.met, second.met));
    const float2 lasting = shares * covered;
    const float2 weights = metal::any(lasting > 0.0F) ? lasting : covered;
    const float total = weights.x + weights.y;
    const float gain = shares.x + shares.y;
    const float filled = metal::saturate(covered.x + covered.y);
    const float4 mixed = total > 0.0F ? shading::mixed(weights.y / total, held, opened) * (filled * gain) : float4(0.0F);
    const float4 image = (fronted ? opening.marked(opener, opening.light, fronts.grained[last], mixed) : mixed) + (1.0F - filled * metal::min(gain, 1.0F)) * scene.frame.surround;
    const float middle = at.excursion();
    const float veiled = scene.camera.veil.a * middle;
    return float4((image.rgb * (1.0F - veiled) + scene.camera.veil.rgb * (veiled * image.a)) * metal::exp2(scene.camera.exposure * middle), image.a);
}

// --- [EXPOSURE]

template <typename Pictures>
[[gnu::always_inline]] static inline auto fronts_seen(const effect_transition_scene& scene, const Transition_location at, const Camera_sight sight, const Pictures& pictures) -> Fronts {
    return fronts_at(scene, with<&Transition_location::uv, &Transition_location::pixel>(at, sight.uv, float2(metal::length(sight.steps[0] * at.extent))), pictures);
}

template <typename Pictures>
[[gnu::always_inline]] static inline auto drawn(const effect_transition_scene& scene, const effect_transition_scene&, const Transition_location at, const Pictures pictures) -> float4 {
    const Camera_sight first = sighted(scene.camera, at, false, pictures);
    const Camera_sight second = sighted(scene.camera, at, true, pictures);
    return flat_picture(scene, at, first, second, scene.front_count > 0U ? fronts_seen(scene, at, first, pictures) : Fronts{}, pictures);
}

template <typename Shots, typename Pictures>
[[gnu::always_inline]] static inline auto exposed(const effect_transition_scene& scene, const effect_transition_scene&, const Shots given, const Pictures pictures) -> metal::float2x4 {
    const effect_transition_camera& camera = scene.camera;

    struct Exposure {
        Fronts fronts;
        metal::float2x4 sum;
    };

    const bool deep = metal::any(float2(camera.parallax) != 0.0F);
    const bool moving = deep || metal::any(float2(camera.travel) != 0.0F) || camera.zoom != 0.0F || camera.roll != 0.0F || camera.defocus > 0.0F || camera.mosaic > 0.0F;
    const uint reads = uint(effect_transition_scene::visits) + (deep ? 2U * (metal::min(camera.steps, uint(effect_transition_limit_steps)) + 1U) : 0U);
    const Shots shots = Shots::of(scene, given.at, uint(effect_transition_limit_visits) / reads);
    return fold(Steps<Shots::most_samples>(shots.count()), Exposure{{}, metal::float2x4(0.0F)}, [&](const uint index, const Exposure prior) {
        const Transition_location at = shots(index);
        const Camera_sight first = sighted(camera, at, false, pictures);
        const Camera_sight second = sighted(camera, at, true, pictures);
        const Fronts fronts = scene.front_count > 0U && (index == 0U || moving) ? fronts_seen(scene, at, first, pictures) : prior.fronts;
        return Exposure{fronts, prior.sum + shots.weighed(index, flat_picture(scene, at, first, second, fronts, pictures))};
    }).sum;
}

#endif
