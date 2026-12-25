#pragma once

#ifdef __METAL_VERSION__

#include "coverage.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/brdf.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/primitives.h"
#include "image_pair.h"
#include "transition_wipes.h"
#include "transitions.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Hinge_sample {
    float along;
    float scale;
    float derivative;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Sources>
static inline auto paired(const shader_container_morph morph, const Pair_location location, const float progress, const Sources sources) -> float4 {
    const float4 rectangle = metal::mix(morph.from_rect, morph.to_rect, progress);
    const float2 extent = metal::max(rectangle.zw * location.extent, 1e-4F);
    const float2 local = (location.uv - rectangle.xy) * location.extent;
    const float radius = metal::mix(morph.from_radius, morph.to_radius, progress);
    const float distance = sdf_continuous_squircle(local - 0.5F * extent, 0.5F * extent, radius);
    const float coverage = sdf_aa_fill(distance, morph.pixel_length);
    const float held = location.from_extent.x == 0.0F ? progress : location.to_extent.x == 0.0F ? 1.0F - progress : 1.0F;
    const float shadow = morph.shadow_feather > 0.0F ? sdf_analytic_shadow(distance, morph.shadow_feather) * held : 0.0F;
    const float2 uv = metal::saturate(local / extent);
    const auto crop = [&](const float2 source) {
        const float2 fit = extent * source.yx;
        return 0.5F + (uv - 0.5F) * safe_div(fit, float2(metal::max(fit.x, fit.y)), float2(1.0F));
    };
    const float weight = feathered(progress - 0.5F, 0.5F * morph.overlap);
    const float4 color = coverage > 0.0F ? pair_mix(sources, crop(location.from_extent), crop(location.to_extent), weight) * coverage : float4(0.0F);
    return blend_normal_premul(premultiply(morph.shadow, shadow), color);
}

static inline auto folded_material(const shader_transition_material material, const float4 pixel, const float2 axis, const float tilt, const float facing, const float crease) -> float4 {
    const auto lit = [&] {
        const float3 normal(axis * tilt, facing);
        const float3 tangent(-axis.y, axis.x, 0.0F);
        const float3 straight = unpremultiply_translucent(pixel).rgb;
        const auto lobes = shading::make_brdf_lobes(normal, tangent, float3(0.0F, 0.0F, 1.0F), {.base_color = packed_float3(straight), .roughness = material.roughness});
        const float3 direct = shading::evaluate_brdf_lobe(lobes, material.light.direction) * material.light.color.rgb;
        const float visibility = 1.0F - material.occlusion * crease;
        const float3 shaded = visibility * metal::mix(direct * pixel.a, pixel.rgb, material.ambient);
        return float4(metal::mix(pixel.rgb, shaded, metal::abs(tilt)), pixel.a);
    };
    return tilt != 0.0F && pixel.a > 0.0F ? lit() : pixel;
}

template <typename Sources>
static inline auto paired(const shader_page_curl page, const Pair_location location, const float progress, const Sources sources) -> float4 {
    const float2 normal = safe_normalize((1.0F - 2.0F * page.corner) * location.extent);
    const float span = metal::dot(metal::abs(normal), location.extent);
    const float radius = metal::min(page.radius, span * 0.5F);
    const float fold = metal::mix(-radius, span + M_PI_F * radius, progress);
    const float along = metal::dot((location.uv - page.corner) * location.extent, normal);
    const float d = fold - along;
    const float fraction = radius > 0.0F ? metal::saturate(d / radius) : 0.0F;
    const float turn = metal::asin(fraction);
    const float2 step = normal / location.extent;
    const float2 front_uv = location.uv - step * (radius * (turn - fraction));
    const float2 back_uv = location.uv + step * (radius * (fraction + turn - M_PI_F));
    const float cover = field_coverage(d - radius, metal::dot(metal::abs(normal), location.pixel_size));
    const bool back = d > 0.0F && radius > 0.0F && metal::all(back_uv == metal::saturate(back_uv));
    const bool visible = cover > 0.0F && (back || metal::all(front_uv == metal::saturate(front_uv)));
    const float cast = d > 0.0F ? page.shadow * metal::fast::exp(-metal::max(d - radius, 0.0F) / metal::max(0.42F * radius, 1.0F)) : 0.0F;
    const float under_shadow = metal::saturate(cast * (d < radius ? 0.65F + 0.35F * fraction : 1.0F));
    const float4 under = sources.to(location.uv) * float4(float3(1.0F - under_shadow), 1.0F);
    const float4 sheet = visible ? sources.from(back ? back_uv : front_uv) : float4(0.0F);
    const float4 paper = back ? float4(metal::mix(sheet.rgb, page.back.rgb * sheet.a, page.back.a), sheet.a) : sheet;
    return blend_normal_premul(under, cover * folded_material(page.material, paper, normal, back ? fraction : -fraction, metal::fast::cos(turn), fraction));
}

static inline auto unfold_hinge(const float along, const float facing, const float perspective) -> Hinge_sample {
    const float divisor = facing - perspective * along;
    const float inverse = divisor > 0.0F ? 1.0F / divisor : 0.0F;
    const float scale = facing * inverse;
    return {along * inverse, scale, scale * inverse};
}

template <typename Sources>
static inline auto paired(const shader_tile_flip flip, const Pair_location location, const float progress, const Sources sources) -> float4 {
    const float2 count = metal::max(flip.count, 1.0F);
    const float2 slot = metal::min(metal::floor(location.uv * count), count - 1.0F);
    const float2 center = (slot + 0.5F) / count;
    const float delay = flip.delay > 0.0F ? flip.delay * pair_map(flip.map, center, location.extent, sources) : 0.0F;
    const float p = flip.delay < 1.0F ? metal::saturate((progress - delay) / (1.0F - flip.delay)) : float(progress >= delay);
    const float2 direction = bearing(flip.angle);
    const float2 local = (location.uv - center) * count;
    const float along = metal::dot(local, direction);
    const float facing = metal::cospi(p);
    const float tilt = metal::sinpi(p);
    const float perspective = flip.perspective * tilt;
    const auto hinge = unfold_hinge(along, metal::abs(facing), perspective);
    const float2 transverse = local - direction * along;
    const float2 source = transverse * hinge.scale + direction * hinge.along;
    const auto covered = [&] {
        const float2 slope = (direction + transverse * perspective) * hinge.derivative - direction * hinge.scale;
        const float2 pixel = location.pixel_size * count / location.extent;
        const float2 footprint = metal::abs(float2(hinge.scale, 0.0F) + direction.x * slope) * pixel.x + metal::abs(float2(0.0F, hinge.scale) + direction.y * slope) * pixel.y;
        const float2 share = interval_coverage(source + 0.5F, float2(1.0F), footprint);
        return share.x * share.y;
    };
    const float coverage = hinge.scale > 0.0F ? covered() : 0.0F;
    const auto panel = [&] {
        const float2 uv = center + metal::clamp(source, -0.5F, 0.5F) / count;
        const float4 color = facing >= 0.0F ? sources.from(uv) : sources.to(uv);
        return folded_material(flip.material, color, direction, metal::copysign(tilt, facing), metal::abs(facing), 0.0F);
    };
    const float shadow = (1.0F - coverage) * flip.material.occlusion * tilt;
    const float4 image = pair_mix(sources, location.uv, location.uv, p) * float4(float3(1.0F - shadow), 1.0F);
    const float4 ground = blend_normal_premul(image, premultiply(flip.ground));
    return coverage > 0.0F ? blend_normal_premul(ground, coverage * panel()) : ground;
}

template <typename Sources>
static inline auto paired(const shader_panel_fold fold, const Pair_location location, const float progress, const Sources sources) -> float4 {
    const float2 axis = bearing(fold.angle);
    const float reach = metal::dot(metal::abs(axis), float2(1.0F));
    const float along = 0.5F + metal::dot(location.uv - 0.5F, axis) / reach;
    const float angle = 0.5F * progress;
    const float facing = metal::cospi(angle);
    const float tilt = metal::sinpi(angle);
    const float folds = metal::max(fold.folds, 1.0F);
    const float slot = metal::clamp(metal::floor(along * folds), 0.0F, folds - 1.0F);
    const float local = along * folds - (slot + 0.5F);
    const float signed_tilt = metal::fract(0.5F * slot) == 0.0F ? tilt : -tilt;
    const auto hinge = unfold_hinge(local, facing, fold.depth * signed_tilt);
    const float footprint = hinge.derivative * folds * metal::dot(metal::abs(axis), location.pixel_size / location.extent) / reach;
    const float coverage = hinge.scale > 0.0F ? interval_coverage(hinge.along + 0.5F, 1.0F, footprint) : 0.0F;
    const float4 target = sources.to(location.uv);
    const auto panel = [&] {
        const float aligned = metal::clamp(hinge.along, -0.5F, 0.5F);
        const float2 uv = metal::saturate(location.uv + axis * ((aligned - local) * reach / folds));
        const float crease = metal::smoothstep(0.36F, 0.5F, metal::abs(aligned));
        return metal::mix(target, folded_material(fold.material, sources.from(uv), axis, signed_tilt, facing, crease), coverage * (1.0F - progress));
    };
    return coverage > 0.0F ? panel() : target;
}

#endif
