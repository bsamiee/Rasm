#pragma once

#ifdef __METAL_VERSION__

#include "graphics/shading/blend.h"
#include "graphics/shading/brdf.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"
#include "transitions.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Pair_location {
    float2 uv;
    float2 extent;
    float2 from_extent;
    float2 to_extent;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PIXELS]

static inline auto pair_texture_extent(const metal::texture2d<float> texture) -> float2 { return metal::is_null_texture(texture) ? float2(0.0F) : float2(texture_extent(texture)); }

static inline auto pair_texture_sample(const metal::texture2d<float> texture, const float2 uv, const metal_pixel_encoding stored = {}, const bool manual_filter = false) -> float4 {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const bool nonlinear = transferred(stored.encoding) || stored.alpha == metal_pixel_alpha_straight;
    const auto decoded = [stored](const float4 pixel) { return display_decoded(pixel, stored); };
    return metal::is_null_texture(texture) ? float4(0.0F)
           : manual_filter || nonlinear    ? bilinear(texture, uv * float2(texture_extent(texture)), metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp, float2(0.0F), decoded)
                                           : decoded(texture.sample(linear, uv));
}

static inline auto pair_texture_endpoint(
    const metal::texture2d<float> image, const float2 extent, const uint2 at, const metal_pixel_encoding input, const metal_pixel_encoding output, const bool manual_filter = false) -> float4 {
    const auto aligned = [&] {
        const float4 texel = image.read(at);
        const bool preserve = input.encoding == output.encoding && input.alpha == output.alpha;
        const bool straight = input.alpha == metal_pixel_alpha_straight && output.alpha == metal_pixel_alpha_straight;
        return preserve   ? float4(texel.rgb, output.alpha == metal_pixel_alpha_opaque ? 1.0F : texel.a)
               : straight ? float4(display_encoded(display_decoded(texel.rgb, input.encoding), output.encoding), texel.a)
                          : display_encoded(display_decoded(texel, input), output);
    };
    return metal::all(pair_texture_extent(image) == extent) ? aligned() : display_encoded(pair_texture_sample(image, (float2(at) + 0.5F) / extent, input, manual_filter), output);
}

// --- [GEOMETRY]

static inline auto pair_edge_envelope(const float2 uv, const float2 reach) -> float {
    const float2 inset = safe_div(metal::min(uv, 1.0F - uv), metal::abs(reach), float2(1.0F));
    return metal::saturate(metal::min(inset.x, inset.y));
}

static inline auto pair_aspect_fill(const float2 uv, const float2 source, const float2 destination) -> float2 {
    const float2 fit = destination / metal::max(source, 1e-5F);
    return 0.5F + (uv - 0.5F) * (fit / metal::max(metal::max(fit.x, fit.y), 1e-5F));
}

template <typename Sources>
static inline auto pair_map(const shader_transition_map map, const float2 uv, const Sources sources) -> float {
    const auto line = [&]() __attribute__((always_inline)) {
        const float2 direction = bearing(map.angle);
        return 0.5F + metal::dot(uv - 0.5F, direction) / metal::dot(metal::abs(direction), float2(1.0F));
    };
    const auto value = [&]() __attribute__((always_inline)) -> float {
        switch (map.kind) {
        case shader_transition_map_kind_direction:
            return line();
        case shader_transition_map_kind_radial:
            return metal::fast::length(uv - map.origin) / metal::max(metal::length(metal::max(map.origin, 1.0F - map.origin)), 1e-5F);
        case shader_transition_map_kind_clock:
            return metal::fract((metal::precise::atan2(uv.y - map.origin.y, uv.x - map.origin.x) - map.angle) / math_tau);
        case shader_transition_map_kind_blinds:
            return metal::fract(line() * map.frequency);
        case shader_transition_map_kind_grid:
            return 2.0F * metal::fast::length(metal::fract(uv * map.frequency) - 0.5F) * M_SQRT1_2_F;
        case shader_transition_map_kind_noise:
            return 0.5F + 0.5F * gradient_noise(uv * map.frequency, map.seed);
        case shader_transition_map_kind_coverage:
            return metal::mix(line(), sources.coverage(map.coverage, uv), map.influence);
        case shader_transition_map_kind_sampled:
            return sources.field(uv).x;
        }
    };
    return metal::saturate(value());
}

template <typename Sources>
static inline auto pair_mix(const thread Sources& sources, const float2 from, const float2 to, const float weight) -> float4 {
    return weight <= 0.0F ? sources.from(from) : weight >= 1.0F ? sources.to(to) : metal::mix(sources.from(from), sources.to(to), weight);
}

template <typename Sources>
static inline auto paired(const shader_linear_crossfade fade, const Pair_location location, const float progress, const Sources sources) -> float4 {
    const float4 from = sources.from(location.uv);
    const float4 to = sources.to(location.uv);
    const float highlights = metal::saturate(straight_luma(from));
    const float speed = 1.0F + fade.highlight_weight * highlights;
    return metal::mix(from, to, metal::fast::powr(progress, speed));
}

template <typename Sources>
static inline auto paired(const shader_map_wipe wipe, const Pair_location location, const float progress, const Sources sources) -> float4 {
    const float value = pair_map(wipe.map, location.uv, sources);
    const float span = metal::max(wipe.softness, wipe.edge);
    const float lead = metal::mix(-span, 1.0F + span, progress);
    const float d = lead - (wipe.inverted == 0U ? value : 1.0F - value);
    const float alpha = wipe.softness > 0.0F ? metal::smoothstep(-wipe.softness, wipe.softness, d) : float(d >= 0.0F);
    const float rim = wipe.edge > 0.0F ? 1.0F - metal::smoothstep(0.0F, wipe.edge, metal::abs(d)) : 0.0F;
    const float2 bend = wipe.refraction > 0.0F && rim > 0.0F ? bearing(wipe.map.angle) * (rim * wipe.refraction) / location.extent : float2(0.0F);
    const float4 image = pair_mix(sources, location.uv + bend, location.uv - bend, alpha);
    const auto band = [&] {
        const float u = metal::saturate(0.5F + d / (2.0F * wipe.edge));
        const float core = metal::fast::exp(-6.0F * (u - 0.5F) * (u - 0.5F));
        const float4 edge_color = metal::mix(wipe.trailing, wipe.leading, u);
        const float4 ember = wipe.refraction > 0.0F ? edge_color : float4(edge_color.rgb + wipe.leading.rgb * (0.9F * core), edge_color.a);
        return premultiply(ember, rim);
    };
    return rim > 0.0F ? blend_normal_premul(image, band()) : image;
}

template <typename Sources>
static inline auto paired(const shader_container_morph morph, const Pair_location location, const float progress, const Sources sources) -> float4 {
    const float4 rectangle = metal::mix(morph.from_rect, morph.to_rect, progress);
    const float2 extent = metal::max(rectangle.zw * location.extent, 1e-4F);
    const float2 local = (location.uv - rectangle.xy) * location.extent;
    const float radius = metal::mix(morph.from_radius, morph.to_radius, progress);
    const float distance = sdf_continuous_squircle(local - 0.5F * extent, 0.5F * extent, radius);
    const float coverage = sdf_aa_fill(distance, metal::max(morph.pixel_length, 0.25F));
    const float shadow = morph.shadow_feather > 0.0F ? sdf_analytic_shadow(distance, morph.shadow_feather) * (location.to_extent.x == 0.0F ? 1.0F - progress : 1.0F) : 0.0F;
    const float2 uv = metal::saturate(local / extent);
    const float overlap = metal::max(0.002F, morph.overlap);
    const float weight = metal::smoothstep(0.5F - 0.5F * overlap, 0.5F + 0.5F * overlap, progress);
    const float4 color = coverage > 0.0F ? pair_mix(sources, pair_aspect_fill(uv, location.from_extent, extent), pair_aspect_fill(uv, location.to_extent, extent), weight) * coverage : float4(0.0F);
    return blend_normal_premul(premultiply(morph.shadow, shadow), color);
}

template <typename Sources>
static inline auto paired(const shader_displace_crossfade fade, const Pair_location location, const float progress, const Sources sources) -> float4 {
    const float2 uv = location.uv;
    const float radius = fade.blur_radius / metal::max(metal::min(location.extent.x, location.extent.y), 1.0F);
    const auto luma = [&](const float2 at) { return straight_luma(metal::mix(sources.from(metal::saturate(at)), sources.to(metal::saturate(at)), 0.5F)); };
    const auto noise = [&] {
        const float2 coordinate = uv * fade.frequency;
        return float2(gradient_noise(coordinate, fade.seed), gradient_noise(coordinate + 9.7F, fade.seed + 1U));
    };
    const auto vector = [&]() __attribute__((always_inline)) -> float2 {
        switch (fade.displacement) {
        case shader_transition_displacement_noise:
            return noise();
        case shader_transition_displacement_luminance:
            return radius > 0.0F ? central_difference(luma, uv, radius) : float2(0.0F);
        case shader_transition_displacement_sampled:
            return sources.field(uv).xy;
        }
    };
    const float2 reach = float2(fade.reach) / location.extent;
    const float2 offset = rotation(fade.angle) * metal::clamp(vector(), -1.0F, 1.0F) * reach * pair_edge_envelope(uv, reach);
    return pair_mix(sources, uv + offset * progress, uv - offset * (1.0F - progress), progress);
}

static inline auto pair_sample_phase(const Pair_location location, const uint seed) -> float { return unit_draws(pcg(uint3(uint2(metal::floor(location.uv * location.extent)), seed))).x; }

template <typename Sources, typename Path>
[[gnu::always_inline]] static inline auto pair_exposure(const shader_transition_shutter shutter, const Pair_location location, const float progress, const Sources sources, const Path path) -> float4 {
    const auto sample = [&](const float time) __attribute__((always_inline)) {
        const float4 uv = path(time);
        return pair_mix(sources, uv.xy, uv.zw, progress);
    };
    const auto exposed = [&] {
        const uint taps = metal::max(shutter.taps, 1U);
        const float phase = pair_sample_phase(location, shutter.seed);
        const auto time = [&](const uint index) {
            const float share = (float(index) + phase) / float(taps);
            const auto tapered = [&] {
                const float edge = metal::sqrt(0.5F * metal::min(share, 1.0F - share));
                return metal::mix(share, share < 0.5F ? edge : 1.0F - edge, shutter.taper);
            };
            return metal::mix(shutter.interval.x, shutter.interval.y, shutter.taper > 0.0F ? tapered() : share);
        };
        return fold(0U, taps, 1U, float4(0.0F), [&](const uint index, const float4 sum) { return sum + sample(time(index)); }) / float(taps);
    };
    return shutter.interval.x == shutter.interval.y ? sample(shutter.interval.x) : exposed();
}

template <typename Sources>
static inline auto paired(const shader_cross_zoom zoom, const Pair_location location, const float progress, const Sources sources) -> float4 {
    const float2 delta = location.uv - zoom.center;
    const float2 middle = zoom.center + delta * zoom.scale;
    return pair_exposure(zoom.shutter, location, progress, sources, [&](const float phase) {
        const float2 shift = delta * phase;
        return float4(middle + shift, middle - shift);
    });
}

template <typename Sources>
static inline auto paired(const shader_whip_pan pan, const Pair_location location, const float progress, const Sources sources) -> float4 {
    const float2 travel = bearing(pan.angle) * pan.distance / location.extent;
    return pair_exposure(pan.shutter, location, progress, sources, [&](const float phase) {
        const float2 point = location.uv + travel * (progress + phase);
        const float4 uv = float4(point, point - travel);
        return 1.0F - metal::abs(2.0F * metal::fract(uv * 0.5F) - 1.0F);
    });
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
    return tilt == 0.0F || pixel.a == 0.0F ? pixel : lit();
}

template <typename Sources>
static inline auto paired(const shader_page_curl page, const Pair_location location, const float progress, const Sources sources) -> float4 {
    const float2 point = location.uv * location.extent;
    const float2 corner = page.corner * location.extent;
    const float2 diagonal = metal::mix(location.extent, -location.extent, page.corner);
    const float2 normal = safe_normalize(diagonal);
    const float span = metal::dot(metal::abs(normal), location.extent);
    const float radius = metal::min(page.radius, span * 0.5F);
    const float fold = metal::mix(-radius, span + M_PI_F * radius, progress);
    const float along = metal::dot(point - corner, normal);
    const float d = fold - along;
    const float fraction = radius > 0.0F ? metal::saturate(d / radius) : 0.0F;
    const float turn = metal::asin(fraction);
    const float2 front_uv = location.uv - normal * (radius * (turn - fraction)) / location.extent;
    const float2 back_uv = (point - normal * (radius * (M_PI_F - turn) - d)) / location.extent;
    const bool back = d > 0.0F && d < radius && metal::all(back_uv == metal::saturate(back_uv));
    const bool front = d < radius && metal::all(front_uv == metal::saturate(front_uv));
    const float cast = d > 0.0F ? page.shadow * metal::fast::exp(-metal::max(d - radius, 0.0F) / metal::max(0.42F * radius, 1.0F)) : 0.0F;
    const float under_shadow = metal::saturate(cast * (d < radius ? 0.65F + 0.35F * fraction : 1.0F));
    const float4 under = sources.to(location.uv) * float4(float3(1.0F - under_shadow), 1.0F);
    const float4 sheet = back || front ? sources.from(back ? back_uv : front_uv) : float4(0.0F);
    const float4 paper = back ? blend_normal_premul(sheet, premultiply(page.back, sheet.a)) : sheet;
    return blend_normal_premul(under, folded_material(page.material, paper, normal, back ? fraction : -fraction, metal::fast::cos(turn), fraction));
}

template <typename Sources>
static inline auto paired(const shader_tile_flip flip, const Pair_location location, const float progress, const Sources sources) -> float4 {
    const float2 count = metal::max(flip.count, 1.0F);
    const float2 slot = metal::min(metal::floor(location.uv * count), count - 1.0F);
    const float2 center = (slot + 0.5F) / count;
    const float delay = flip.delay > 0.0F ? flip.delay * pair_map(flip.map, center, sources) : 0.0F;
    const float p = flip.delay < 1.0F ? metal::saturate((progress - delay) / (1.0F - flip.delay)) : float(progress >= delay);
    const float2 direction = bearing(flip.angle);
    const float2 local = (location.uv - center) * count;
    const float along = metal::dot(local, direction);
    const float facing = metal::cospi(p);
    const float depth = flip.perspective * metal::sinpi(p);
    const float divisor = metal::abs(facing) - along * depth;
    const float projected = along / metal::max(divisor, 1e-5F);
    const float2 unprojected = local * (1.0F + depth * projected) + direction * (projected - along * (1.0F + depth * projected));
    const float2 uv = center + metal::clamp(unprojected, -0.5F, 0.5F) / count;
    const bool visible = divisor > 0.0F && metal::all(metal::abs(unprojected) < 0.5F);
    const float4 tile = !visible ? float4(0.0F) : facing >= 0.0F ? sources.from(uv) : sources.to(uv);
    const float tilt = metal::sinpi(p);
    const float4 lit_tile = folded_material(flip.material, tile, direction, metal::copysign(tilt, facing), metal::abs(facing), 0.0F);
    const float gap_shadow = !visible ? flip.material.occlusion * tilt : 0.0F;
    const float4 base = blend_normal_premul(pair_mix(sources, location.uv, location.uv, p) * float4(float3(1.0F - gap_shadow), 1.0F), premultiply(flip.ground));
    return blend_normal_premul(base, lit_tile);
}

template <typename Sources>
static inline auto paired(const shader_panel_fold fold, const Pair_location location, const float progress, const Sources sources) -> float4 {
    const float2 axis = metal::abs(bearing(fold.angle));
    const float reach = metal::dot(axis, float2(1.0F));
    const float along = metal::dot(location.uv, axis) / reach;
    const float facing = metal::cospi(0.5F * progress);
    const float depth = fold.depth * metal::sinpi(0.5F * progress);
    const float folds = metal::max(fold.folds, 1.0F);
    const float center = (metal::min(metal::floor(along * folds), folds - 1.0F) + 0.5F) / folds;
    const float local = (along - center) * folds;
    const float alternating = metal::select(-1.0F, 1.0F, metal::fract(center * folds * 0.5F) < 0.5F);
    const float projection = facing - depth * alternating * local;
    const float unfolded = local / metal::max(projection, 1e-5F);
    const float2 uv = metal::saturate(location.uv + axis * ((metal::clamp(unfolded, -0.5F, 0.5F) - local) * reach / folds));
    const float crease = metal::smoothstep(0.36F, 0.5F, metal::abs(unfolded));
    const float4 target = sources.to(location.uv);
    const bool covered = metal::abs(unfolded) < 0.5F && projection > 0.0F;
    const auto panel = [&]() { return folded_material(fold.material, sources.from(uv), axis, alternating * metal::sinpi(0.5F * progress), facing, crease); };
    return covered ? metal::mix(panel(), target, progress) : target;
}

// --- [REVEALS]

static inline auto revealed(const float progress, const float feather, const float order) -> float {
    const float front = metal::mix(-feather, 1.0F + feather, progress);
    return feather > 0.0F ? metal::smoothstep(order - feather, order + feather, front) : metal::step(order, front);
}

template <typename Sources>
static inline auto paired(const shader_liquid_wipe wipe, const Pair_location at, const float p, const Sources sources) -> float4 {
    const float2 uv = metal::select(at.uv, 1.0F - at.uv, wipe.flow < 0.0F);
    const float wave = wipe.amplitude * metal::clamp(gradient_noise(uv * wipe.frequency, wipe.seed), -1.0F, 1.0F);
    const float margin = wipe.amplitude + wipe.feather;
    const float distance = metal::dot(uv, metal::abs(wipe.flow)) + wave - metal::mix(-margin, 1.0F + margin, p);
    const float weight = wipe.feather > 0.0F ? metal::smoothstep(-wipe.feather, wipe.feather, -distance) : float(distance <= 0.0F);
    const float normalized = distance / metal::max(wipe.band, FLT_EPSILON);
    const float2 shift = wipe.flow * wipe.reach * metal::fast::exp(-normalized * normalized) * metal::sinpi(p) / at.extent;
    return pair_mix(sources, at.uv + shift, at.uv - shift, weight);
}

template <typename Sources>
static inline auto paired(const shader_genie_warp warp, const Pair_location at, const float p, const Sources sources) -> float4 {
    const float lift = p * warp.lift;
    const auto profile = [&](const float along) -> Funnel_section {
        const float curve = metal::smoothstep(0.0F, 1.0F, along);
        const float share = p * metal::smoothstep(0.0F, 1.0F, curve);
        return {metal::mix(0.5F, warp.target, share), 1.0F - warp.pinch * share};
    };
    const Funnel_sample source = funnel_source(at.uv, float2(lift, 1.0F), 0.5F, profile);
    const float2 inset = metal::min(source.point, 1.0F - source.point) * source.scale * at.extent;
    const float edge = metal::min(inset.x, inset.y);
    const float outside = 1.0F - metal::smoothstep(-1.0F, 1.5F, edge);
    return pair_mix(sources, metal::saturate(source.point), at.uv, metal::max(outside, metal::smoothstep(warp.lift, 1.0F, p)));
}

template <typename Sources>
static inline auto paired(const shader_crosswarp warp, const Pair_location at, const float p, const Sources sources) -> float4 {
    const float along = 0.5F + warp.direction * (at.uv.x - 0.5F);
    const float envelope = metal::sinpi(p);
    const float bend = envelope * warp.curvature * (at.uv.y - 0.5F);
    const float feather = metal::max(warp.feather * envelope, warp.pixel);
    const float edge = metal::mix(-feather, 1.0F + feather, p) + bend;
    const float2 offset(warp.direction * (p - warp.compression * along + bend), 0.0F);
    const float2 from = at.uv - offset * p / (1.0F - warp.compression * p);
    const float2 to = at.uv + offset * (1.0F - p) / (1.0F - warp.compression * (1.0F - p));
    return pair_mix(sources, from, to, metal::smoothstep(-feather, feather, edge - along));
}

template <typename Sources>
static inline auto paired(const shader_swirl swirl, const Pair_location at, const float p, const Sources sources) -> float4 {
    const float2 point = (at.uv - swirl.center) * at.extent;
    const float radius = swirl.radius * metal::min(at.extent.x, at.extent.y);
    const float factor = metal::saturate(1.0F - metal::fast::length(point) / radius);
    const float angle = swirl.angle * metal::fast::powr(factor, swirl.falloff);
    const auto rotated = [&](const float weight) { return swirl.center + rotation(angle * weight) * point / at.extent; };
    return angle == 0.0F ? pair_mix(sources, at.uv, at.uv, p) : pair_mix(sources, rotated(p), rotated(p - 1.0F), p);
}

template <typename Sources>
static inline auto paired(const shader_pixelate pixel, const Pair_location at, const float p, const Sources sources) -> float4 {
    const float2 uv = (metal::floor(at.uv * at.extent / pixel.block) + 0.5F) * pixel.block / at.extent;
    return pair_mix(sources, uv, uv, p);
}

template <typename Sources>
static inline auto paired(const shader_radial_sweep sweep, const Pair_location at, const float p, const Sources sources) -> float4 {
    const float2 point = (at.uv - sweep.center) * at.extent;
    const float angle = metal::all(point == 0.0F) ? 0.0F : metal::fract(sweep.direction * (metal::precise::atan2(point.y, point.x) - sweep.start) / math_tau);
    return pair_mix(sources, at.uv, at.uv, revealed(p, sweep.feather, angle));
}

template <typename Sources>
static inline auto paired(const shader_wind_dissolve wind, const Pair_location at, const float p, const Sources sources) -> float4 {
    const float along = 0.5F + wind.direction * (at.uv.x - 0.5F);
    const float order = metal::mix(along, unit_draws(int4(int2(at.uv * at.extent / wind.grain), 0, 0), wind.seed).x, wind.noise);
    const float2 drift(wind.reach * wind.direction / at.extent.x, 0.0F);
    return pair_mix(sources, at.uv + drift * p, at.uv - drift * (1.0F - p), revealed(p, wind.feather, order));
}

template <typename Sources>
static inline auto paired(const shader_geometric_grid grid, const Pair_location at, const float p, const Sources sources) -> float4 {
    const float2 point = at.uv * at.extent / grid.cell;
    const float2 center = metal::saturate((metal::floor(point) + 0.5F) * grid.cell / at.extent);
    const float delay = pair_map(grid.order, center, sources);
    const float local = metal::saturate(p + grid.stagger * (p - delay));
    const float2 cell = metal::abs(metal::fract(point) - 0.5F);
    return pair_mix(sources, at.uv, at.uv, revealed(local, grid.feather, 1.0F - cell.x - cell.y));
}

template <typename Sources>
static inline auto paired(const shader_fluid_dust dust, const Pair_location at, const float p, const Sources sources) -> float4 {
    const float2 point = at.uv * dust.frequency;
    const float2 stream(gradient_noise(point, dust.seed), gradient_noise(point, branch(dust.seed, 1U)));
    const float2 shift = metal::clamp(stream, -1.0F, 1.0F) * dust.drift / at.extent;
    const float order = metal::mix(1.0F - at.uv.y, unit_draws(int4(int2(at.uv * at.extent), 0, 0), branch(dust.seed, 2U)).x, dust.noise);
    return pair_mix(sources, at.uv + shift * p, at.uv - shift * (1.0F - p), revealed(p, dust.feather, order));
}

template <typename Endpoint, typename Apply>
static inline auto pair_transition(const float progress, const Endpoint endpoint, const Apply apply) -> float4 {
    return progress <= 0.0F ? endpoint(false) : progress >= 1.0F ? endpoint(true) : apply();
}

#endif
