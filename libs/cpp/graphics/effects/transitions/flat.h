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
    const float2 opening = blur > 0.0F ? iris_point(with<&metal_iris_parameters::circumradius>(camera.iris, 1.0F), at.lens) * blur / meters : float2(0.0F);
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
    const effect_transition_scene& scene, const Transition_location at, const Camera_sight first, const Camera_sight second, const Fronts fronts, const Pictures& pictures) -> float4 {
    const auto passage = Front_passage<Pictures>::of(scene, at, fronts, pictures);
    const float share = passage.opening.changed;
    const auto held = [&] {
        const float4 color = passage.first(first.uv, first.steps);
        return passage.raised() ? lit(scene, color, passage.normal({}), float3(0.0F, 0.0F, 1.0F), 1.0F, 1.0F) : color;
    };
    const effect_transition_dissolve& dissolve = scene.camera.dissolve;
    const float2 shares = float2((1.0F - share) * (1.0F - left(dissolve, at.progress)), 1.0F - (1.0F - share) * (1.0F - arrived(dissolve, at.progress, 0.0F)));
    const float2 covered = float2(first.covered, second.covered) * (first.met == second.met ? float2(1.0F) : float2(first.met, second.met));
    const float2 lasting = shares * covered;
    const float2 weights = metal::any(lasting > 0.0F) ? lasting : covered;
    const float total = weights.x + weights.y;
    const float gain = shares.x + shares.y;
    const float filled = metal::saturate(covered.x + covered.y);
    const float4 mixed = total > 0.0F ? shading::mixed(weights.y / total, held, [&] { return passage.second(second.uv, second.steps); }) * (filled * gain) : float4(0.0F);
    const float4 image = passage.marked(mixed) + (1.0F - filled * metal::min(gain, 1.0F)) * scene.frame.surround;
    const float middle = at.excursion();
    const float veiled = scene.camera.veil.a * middle;
    return float4((image.rgb * (1.0F - veiled) + scene.camera.veil.rgb * (veiled * image.a)) * metal::exp2(scene.camera.exposure * middle), image.a);
}

// --- [EXPOSURE]

template <typename Pictures>
[[gnu::always_inline]] static inline auto drawn(const effect_transition_scene& scene, const effect_transition_scene&, const Transition_location at, const Pictures pictures) -> float4 {
    const Camera_sight first = sighted(scene.camera, at, false, pictures);
    return flat_picture(scene, at, first, sighted(scene.camera, at, true, pictures), fronts_seen(scene, at, first.uv, first.steps, pictures), pictures);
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
        const Fronts fronts = index == 0U || moving ? fronts_seen(scene, at, first.uv, first.steps, pictures) : prior.fronts;
        return Exposure{fronts, prior.sum + shots.weighed(index, flat_picture(scene, at, first, sighted(camera, at, true, pictures), fronts, pictures))};
    }).sum;
}

#endif
