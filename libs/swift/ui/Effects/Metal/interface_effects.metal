#include <metal_stdlib>

#include "effect.h"
#include "graphics/effects/interface.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/optics.h"

#pragma METAL fp math_mode(relaxed)

// --- [TYPES] ---------------------------------------------------------------------------

enum class Veil_light : uint { sampled, mapped };

// --- [MODELS] --------------------------------------------------------------------------

struct Merge_field {
    float4 material;
    float2 gradient;
    float nearest;
    float weight;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto region_distance(const float2 point, const shader_region region) -> float {
    const float2 half_size = 0.5F * region.rectangle.zw;
    return metal::all(half_size > 0.0F) ? sdf_shape_distance(point - (region.rectangle.xy + half_size), half_size, region.radii, true) : INFINITY;
}

static inline auto region_contour(const float2 point, const shader_region region) -> Field_contour {
    const float2 half_size = 0.5F * region.rectangle.zw;
    const float2 local = point - (region.rectangle.xy + half_size);
    const float2 selected = metal::select(region.radii.xz, region.radii.yw, local.x > 0.0F);
    return sdf_shape_contour(local, half_size, metal::select(selected.x, selected.y, local.y > 0.0F), true);
}

static inline auto region_reach(const float2 point, const float4 rectangle) -> float {
    const float2 outside = metal::max(rectangle.xy - point, point - rectangle.xy - rectangle.zw);
    return metal::max3(outside.x, outside.y, 0.0F);
}

template <typename T, typename Step, typename Done>
static inline auto regions_folded(const uint count, const T initial, const Step step, const Done done) -> decltype(done(initial)) {
    const auto fold = [&](const auto& self, const uint index, const T held) -> decltype(done(initial)) { return index < count ? self(self, index + 1U, step(index, held)) : done(held); };
    return fold(fold, 0U, initial);
}

static inline auto over(const float4 foreground, const float4 background) -> float4 { return blend_normal_premul(background, foreground); }

static inline auto composited(const Site at, const float4 overlay) -> half4 { return at.shown(over(overlay, at.linear(at.color))); }

static inline auto falloff(const float fraction, const float power) -> float {
    const float coverage = 1.0F - metal::smoothstep(0.0F, 1.0F, fraction);
    return power == 1.0F ? coverage : metal::fast::powr(coverage, power);
}

// --- [REGIONS]

template <typename Material>
static inline auto merged_control(const Site at, const shader_control_merge record, const Material material) -> float4 {
    const device shader_merge_region* const regions = at.items<shader_merge_region>();
    const float2 point = at.position - at.bounds.xy;
    const auto share = [&](const float lead) { return record.radius > 0.0F ? metal::fast::exp(lead / record.radius) : float(lead == 0.0F); };
    const auto blended = [&](const Merge_field field) {
        const float4 color = field.material / field.weight;
        const float2 gradient = field.gradient / field.weight;
        const float distance = field.nearest - record.radius * metal::fast::log(field.weight);
        const float shoulder = metal::smoothstep(-metal::max(record.radius * 0.85F, 4.0F * at.pixel), 0.0F, distance);
        const float directional = metal::dot(gradient, record.light);
        const float bevel = record.shading * directional * (0.45F + 0.55F * shoulder);
        const float glint = metal::fast::powr(metal::saturate(directional), 4.0F) * shoulder * record.shading * 0.65F;
        const float3 shaded = color.rgb * (1.0F + bevel) + float3(glint * color.a);
        const float fill = sdf_aa_fill(distance, at.pixel);
        const float stroke = sdf_aa_stroke(distance, record.rim, at.pixel);
        const float4 rim_lit = premultiply(record.rim_color, stroke * (0.65F + 0.35F * metal::saturate(directional)));
        return over(rim_lit, float4(shaded, color.a) * fill);
    };
    return regions_folded(
        record.regions,
        Merge_field{float4(0.0F), float2(0.0F), metal::max(record.rim, at.pixel) + 3.0F * record.radius, 0.0F},
        [&](const uint index, const Merge_field held) {
            const auto merged = [&] {
                const Field_contour contour = region_contour(point, regions[index].region);
                const float nearest = metal::min(held.nearest, contour.distance);
                const float lead = nearest - contour.distance;
                const auto joined = [&]() -> Merge_field {
                    const float weight = share(lead);
                    const float kept = share(nearest - held.nearest);
                    return {kept * held.material + weight * material(regions[index], contour), kept * held.gradient + weight * contour.slope, nearest, kept * held.weight + weight};
                };
                return lead >= -record.support ? joined() : held;
            };
            return region_reach(point, regions[index].region.rectangle) <= metal::max(held.nearest, 0.0F) + record.support ? merged() : held;
        },
        [&](const Merge_field field) { return field.weight > 0.0F ? blended(field) : float4(0.0F); });
}

struct Control_merge {
    shader_control_merge record;

    auto operator()(const Site at) const -> half4 {
        return composited(at, merged_control(at, record, [](const shader_merge_region region, const Field_contour) { return premultiply(region.fill); }));
    }
};

struct Content_merge {
    shader_control_merge record;

    auto operator()(const Layer_site at) const -> half4 {
        const Site site = at;
        const float2 local = site.position - site.bounds.xy;
        const auto material = [&](const shader_merge_region merged, const Field_contour contour) {
            const float4 rectangle = merged.region.rectangle;
            const float2 anchor = metal::clamp(contour.distance > 0.0F ? local - contour.slope * (contour.distance + site.pixel) : local, rectangle.xy, rectangle.xy + rectangle.zw);
            const float2 reachable = local + metal::clamp(anchor - local, -record.reach, record.reach);
            return site.linear(at.clamped(site.bounds.xy + reachable));
        };
        return swiftui_contains(site.position, site.bounds) ? site.shown(merged_control(site, record, material)) : half4(0.0H);
    }
};

template <typename Source>
struct Spotlight {
    shader_spotlight record;

    auto shade(const Site at, const half4 original) const -> half4 {
        const device shader_region* const regions = at.items<shader_region>();
        const float2 point = at.position - at.bounds.xy;
        const float4 current = at.linear(original);
        const float distance = regions_folded(
            record.regions,
            metal::max3(record.feather, record.rim, at.pixel),
            [&](const uint index, const float held) {
                return region_reach(point, regions[index].rectangle) < metal::max(held, 1e-4F) ? metal::min(held, region_distance(point, regions[index])) : held;
            },
            [](const float held) { return held; });
        const float outside = 1.0F - falloff(distance / metal::max(record.feather, at.pixel), record.falloff);
        const float3 resting = metal::mix(current.rgb, float3(rec709_luma(current.rgb)), record.desaturation * outside);
        const float rim = record.rim > 0.0F && distance > 0.0F ? falloff(distance / record.rim, record.falloff) : 0.0F;
        return at.shown(over(premultiply(record.rim_color, rim), over(premultiply(record.dim, outside), float4(resting, current.a))));
    }

    auto operator()(const Source source) const -> half4 {
        const Site at = source;
        const half4 original = source.center();
        return swiftui_contains(at.position, at.bounds) && (record.dim.a > 0.0F || record.rim_color.a > 0.0F || record.desaturation > 0.0F) ? shade(at, original) : original;
    }
};

// --- [CONTROLS]

struct Pointer_light {
    shader_pointer_light record;

    auto operator()(const Site at) const -> half4 {
        const float2 point = at.position - at.bounds.xy;
        const float distance = region_distance(point, {float4(0.0F, 0.0F, at.bounds.zw), record.radii});
        const float border = sdf_aa_stroke(distance, record.border, at.pixel);
        const float fill = sdf_aa_fill(distance, at.pixel);
        const float intensity = record.presence * falloff(metal::fast::length(point - record.position) / record.radius, record.falloff);
        return composited(at, premultiply(record.color, intensity * metal::mix(fill * record.fill, 1.0F, border)));
    }
};

template <Veil_light Light>
struct Contrast_veil {
    shader_contrast_veil record;

    auto luminance(const Layer_site at, const half4 center) const -> float {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        const float2 blur = float2(record.blur, 0.0F);
        const auto mapped = [&] {
            const float2 history = float2(at.site.image.sample(linear, at.site.uv()).rg);
            return metal::mix(history.x, history.y, record.history);
        };
        const auto sampled = [&] {
            const float middle = straight_luma(at.site.linear(center));
            const auto around = [&](const auto... offset) { return (... + straight_luma(at.site.linear(at.clamped(at.site.position + offset)))) / float(sizeof...(offset)); };
            return record.blur > 0.0F && record.center < 1.0F ? metal::mix(around(-blur, blur, -blur.yx, blur.yx), middle, record.center) : middle;
        };
        return Light == Veil_light::mapped ? mapped() : sampled();
    }

    auto veiled(const Site at, const half4 current, const float luminance) const -> half4 {
        const float background = metal::max(luminance, 0.0F);
        const auto veil = [&] {
            const float target = record.pole == 0.0F ? record.dark : record.light;
            const float factor = metal::saturate(safe_div(target - background, record.pole - background));
            const float gap = metal::min(background - record.dark, record.light - background);
            const float fade = record.softness > 0.0F ? metal::smoothstep(0.0F, record.softness, gap) : 1.0F;
            return at.shown(over(premultiply(float4(float3(record.pole), 1.0F), metal::min(record.limit, factor) * fade), at.linear(current)));
        };
        return background > record.dark && background < record.light ? veil() : current;
    }

    auto operator()(const Layer_site at) const -> half4 {
        const auto shade = [&] {
            const half4 center = at.center();
            return record.limit > 0.0F ? veiled(at.site, center, luminance(at, center)) : center;
        };
        return swiftui_contains(at.site.position, at.site.bounds) ? shade() : half4(0.0H);
    }
};

struct Selection_ants {
    shader_selection_ants record;

    auto edge(const float2 at, const float sampled, const float pixel) const -> float4 {
        const float distance = record.range > 0.0F ? (2.0F * sampled - 1.0F) * record.range : sampled;
        const float dash = metal::max(pixel, record.dash);
        const float phase = (at.x + at.y) * M_SQRT1_2_F - record.phase;
        const float wave = metal::abs(2.0F * metal::fract(phase / (2.0F * dash)) - 1.0F);
        const float stripe = metal::smoothstep(0.5F - 0.5F * pixel / dash, 0.5F + 0.5F * pixel / dash, wave);
        return premultiply(metal::mix(record.first, record.second, stripe), sdf_aa_stroke(distance, record.width, pixel));
    }

    auto operator()(const Site at) const -> half4 {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        return composited(at, edge(at.position, float(at.image.sample(linear, at.uv()).r), at.pixel));
    }
};

struct Voice_orb {
    shader_voice_orb record;

    auto operator()(const Site at) const -> half4 {
        const float radius = metal::max(1.0F, metal::min(at.bounds.z, at.bounds.w) * 0.5F - record.rim);
        const float2 position = at.centered() / radius;
        const float sq = metal::dot(position, position);
        const float dist_unit = metal::fast::sqrt(sq);
        const float distance = (dist_unit - 1.0F) * radius;
        const float coverage = sdf_aa_fill(distance, at.pixel);
        const float halo = record.halo_gain * sdf_analytic_shadow(metal::max(0.0F, distance), metal::max(record.rim * 1.15F, at.pixel)) * (1.0F - coverage) * (0.38F + 0.62F * record.level);
        const auto lit = [&] {
            const float facing = metal::fast::sqrt(metal::max(0.0F, 1.0F - sq));
            const float3 normal = float3(position, facing);
            const float turn = 2.0F * record.phase;
            const float2 turn_phase = float2(metal::cospi(turn), metal::sinpi(turn));
            const float swirl_angle = turn * (1.0F + 2.2F * record.agitation) + (1.0F - facing) * (1.4F + 2.4F * record.agitation);
            const float2 spun = rotation(swirl_angle) * position;
            const float3 sample_a = float3(spun, facing) * (record.frequency * (1.15F + 1.4F * record.agitation)) + float3(0.0F, turn_phase.x, turn_phase.y);
            const float3 sample_b = float3(position.yx, facing) * (record.frequency * 2.1F) - float3(turn_phase.y, 0.0F, turn_phase.x);
            const float n1 = record.turbulence > 0.0F ? gradient_noise(sample_a, record.seed) : 0.0F;
            const float n2 = record.turbulence > 0.0F ? gradient_noise(sample_b, branch(record.seed, 1U)) : 0.0F;
            const float ribbon_a = metal::fast::powr(0.5F + 0.5F * metal::sinpi(2.4F * spun.y + turn + 1.6F * record.turbulence * n1), 2.5F);
            const float ribbon_b = metal::fast::powr(0.5F + 0.5F * metal::cospi(3.2F * (spun.x - spun.y) - 1.4F * turn + 1.4F * record.turbulence * n2), 3.0F);
            const float speaking_wave = metal::saturate(0.5F + 0.5F * metal::sinpi(5.0F * dist_unit - 2.0F * turn + n1)) * (record.bands.x * 0.45F + record.bands.y * 0.55F + record.bands.z * 0.35F);
            const float fresnel = fresnel_schlick(facing, 0.06F);
            const float3 accent = record.color.rgb;
            const float3 deep = accent * (0.14F + 0.24F * facing);
            const float energy = (0.35F + 0.65F * record.level) * (0.55F * ribbon_a + 0.45F * ribbon_b + 0.65F * speaking_wave);
            const float ribbon = ribbon_a * ribbon_b * (0.45F + 0.55F * record.level) * record.ribbon_gain * record.ribbon.a;
            const float3 plasma = accent * (energy * 1.15F) + record.ribbon.rgb * ribbon;
            const float3 key_half = safe_normalize(float3(record.glint, 1.0F));
            const float specular = metal::fast::powr(metal::saturate(metal::dot(normal, key_half)), record.gloss) * record.highlight_gain;
            const float edge_glow = fresnel * (0.55F + 0.65F * record.level + 0.35F * record.bands.z);
            const float3 highlight = record.highlight.rgb * (record.highlight.a * (specular + 0.35F * edge_glow));
            const float3 sphere_rgb = metal::max((deep + plasma) * record.emission + accent * edge_glow + highlight, 0.0F);
            const float sphere_alpha = metal::saturate(metal::mix(record.opacity.x, record.opacity.y, metal::saturate(fresnel + 0.45F * energy))) * record.color.a;
            const float4 interior = premultiply(float4(sphere_rgb, sphere_alpha), coverage);
            const float4 outer = float4(accent * (halo * (0.75F + 0.5F * record.emission)), metal::saturate(halo * 0.55F * record.color.a));
            return composited(at, over(interior, outer));
        };
        return coverage + halo > 0.001F ? lit() : at.color;
    }
};

struct Pixel_loupe {
    shader_pixel_loupe record;

    auto operator()(const Layer_site at) const -> half4 {
        const Site site = at;
        const float pixel = site.pixel;
        const float2 local = site.position - site.bounds.xy;
        const float coverage = sdf_aa_fill(region_distance(local, record.region), pixel);
        const half4 current = at.center();
        const auto magnified = [&] {
            const float2 grid = (record.center + (local - record.anchor) / record.zoom) / pixel;
            const float2 cell = metal::floor(grid);
            const float2 low = metal::min(float2(pixel * 0.5F), site.bounds.zw * 0.5F);
            const half4 color = at.layer.sample(site.bounds.xy + metal::clamp((cell + 0.5F) * pixel, low, site.bounds.zw - low));
            const float2 fraction = grid - cell;
            const float2 edge = metal::min(fraction, 1.0F - fraction) * (pixel * record.zoom);
            const float line = (1.0F - metal::smoothstep(0.0F, pixel, metal::min(edge.x, edge.y))) * metal::smoothstep(5.0F, 7.0F, pixel * record.zoom);
            const bool marked = metal::all(cell == metal::floor(record.center / pixel) + record.marked);
            const float4 inside = over(premultiply(marked ? record.mark : record.grid, line), site.linear(color));
            return site.shown(metal::mix(site.linear(current), inside, coverage));
        };
        return coverage > 0.0F && swiftui_contains(site.position, site.bounds) ? magnified() : current;
    }
};

struct Liquid_level {
    shader_liquid_level record;

    auto operator()(const Site at) const -> half4 {
        const float2 point = at.position - at.bounds.xy;
        const float mask = sdf_aa_fill(region_distance(point, record.region), at.pixel);
        const float amount = record.value;
        const auto filled = [&] {
            const float2 extent = metal::max(record.region.rectangle.zw, 1e-4F);
            const float2 uv = metal::saturate((point - record.region.rectangle.xy) / extent);
            const float4 fill = metal::mix(record.top, record.bottom, metal::smoothstep(1.0F - amount, 1.0F, uv.y));
            const auto meniscus = [&] {
                const float traveled = 2.0F * record.phase.x;
                const float3 site(uv.x * metal::max(record.waves.x, record.waves.y), metal::cospi(traveled), metal::sinpi(traveled));
                const float noise = record.noise > 0.0F && record.amplitude > 0.0F ? record.noise * gradient_noise(site, record.seed) : 0.0F;
                const float2 ripple = metal::sinpi(2.0F * (record.waves * uv.x + record.phase + noise));
                const float2 back_ripple = metal::sinpi(2.0F * (record.waves * float2(1.18F, 0.85F) * uv.x - record.phase * 0.72F + float2(0.37F, 0.61F) - noise * 0.7F));
                const float tilt = (uv.x - 0.5F) * record.tilt;
                const float wave = metal::dot(ripple, float2(0.67F, 0.33F)) * record.amplitude;
                const float back_wave = metal::dot(back_ripple, float2(0.62F, 0.38F)) * (record.amplitude * 0.85F);
                const float wall = metal::min(uv.x, 1.0F - uv.x) * extent.x;
                const float rise = record.meniscus * metal::fast::exp(-wall / metal::max(2.0F * at.pixel, 0.5F));
                const float attenuation = 4.0F * amount * (1.0F - amount);
                const float wet = (1.0F - amount - uv.y) * extent.y + attenuation * (tilt + wave - rise);
                const float back_wet = (1.0F - amount - uv.y) * extent.y + attenuation * (tilt * 0.85F + back_wave - rise * 0.6F) - record.amplitude * 0.35F * attenuation;
                const float4 back_layer = premultiply(float4(record.top.rgb * 0.82F, record.top.a * 0.42F), sdf_aa_fill(back_wet, at.pixel));
                const float crest_glow = metal::fast::exp(-metal::max(-wet, 0.0F) / metal::max(record.amplitude * 2.4F, 4.0F * at.pixel)) * 0.22F;
                const float4 body_color = float4(fill.rgb + record.rim.rgb * crest_glow, fill.a);
                const float4 front_layer = over(premultiply(record.rim, sdf_aa_stroke(wet, metal::max(1.35F * at.pixel, 1.0F), at.pixel)), premultiply(body_color, sdf_aa_fill(wet, at.pixel)));
                return over(front_layer, back_layer);
            };
            return composited(at, (amount < 1.0F ? meniscus() : premultiply(fill)) * mask);
        };
        return amount > 0.0F && mask > 0.0F ? filled() : at.color;
    }
};

struct Hold_fill {
    shader_hold_fill record;

    auto operator()(const Site at) const -> half4 {
        const float2 local = at.position - at.bounds.xy;
        const float distance = region_distance(local, record.region);
        const float radial = metal::fast::length(local - record.press) - record.radius;
        const float mask = sdf_aa_fill(distance, at.pixel);
        const float fill = record.progress <= 0.0F ? 0.0F : record.progress >= 1.0F ? mask : sdf_aa_fill(metal::max(distance, radial), at.pixel);
        const float active = float(record.progress > 0.0F && record.progress < 1.0F);
        const float rim = active * sdf_aa_stroke(radial, record.edge, at.pixel) * mask;
        const float wake = active * metal::fast::exp(-metal::max(-radial, 0.0F) / metal::max(record.edge * 5.0F, 6.0F * at.pixel)) * fill;
        const float4 body = float4(record.fill.rgb + record.rim.rgb * (0.28F * wake), record.fill.a);
        return composited(at, over(premultiply(record.rim, rim), premultiply(body, fill)));
    }
};

struct Scan_reveal {
    shader_scan_reveal record;

    auto operator()(const Site at) const -> half4 {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        constexpr metal::sampler nearest(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::nearest);
        const auto revealed = [&] {
            const float2 uv = at.uv();
            const float span = metal::dot(metal::abs(record.axis), at.bounds.zw);
            const float wave = metal::mix(-record.width, span + record.width, record.progress);
            const float distance = wave - (metal::dot(at.centered(), record.axis) + 0.5F * span);
            const float inner = metal::min(record.width * record.feather, record.width - at.pixel);
            const float band = 1.0F - metal::smoothstep(inner, record.width, metal::abs(distance));
            const float edge = band > 0.0F ? float(at.image.sample(linear, uv).r) : 0.0F;
            const float decay = distance > 0.0F ? metal::fast::exp(-distance / record.decay) * metal::smoothstep(0.0F, record.width, distance) : 0.0F;
            const auto wake = [&] {
                const float region = float(at.image.sample(nearest, uv).g);
                const uint key = as_type<uint>(region);
                const float tint = key != 0U ? unit_draws(pcg(uint3(key, 0U, 0U))).x : 0.0F;
                const float2 coordinate = (at.position - at.bounds.xy) / record.grid;
                const float2 fraction = metal::fract(coordinate);
                const float2 grid = metal::min(fraction, 1.0F - fraction) * record.grid;
                const float guide = 1.0F - metal::smoothstep(0.0F, at.pixel, metal::min(grid.x, grid.y));
                return over(premultiply(record.color, guide * record.guides), premultiply(record.tint, tint)) * decay;
            };
            const float active = 1.0F - metal::smoothstep(0.92F, 1.0F, record.progress);
            return composited(at, over(premultiply(record.color, metal::saturate(band * (0.2F + edge))), decay > 0.0F ? wake() : float4(0.0F)) * active);
        };
        return record.progress > 0.0F && record.progress < 1.0F ? revealed() : at.color;
    }
};

// --- [COMPOSITION] ---------------------------------------------------------------------

INSTANTIATE_EFFECT("control_merge", color_effect, Control_merge);
INSTANTIATE_EFFECT("content_merge", layer_effect, Content_merge);
INSTANTIATE_EFFECT("pointer_light", color_effect, Pointer_light);
INSTANTIATE_EFFECT("contrast_veil", layer_effect, Contrast_veil<Veil_light::sampled>);
INSTANTIATE_EFFECT("mapped_contrast_veil", layer_effect, Contrast_veil<Veil_light::mapped>);
INSTANTIATE_EFFECT("spotlight", color_effect, Spotlight<Site>);
INSTANTIATE_EFFECT("layer_spotlight", layer_effect, Spotlight<Layer_site>);
INSTANTIATE_EFFECT("selection_ants", color_effect, Selection_ants);
INSTANTIATE_EFFECT("voice_orb", color_effect, Voice_orb);
INSTANTIATE_EFFECT("pixel_loupe", layer_effect, Pixel_loupe);
INSTANTIATE_EFFECT("liquid_level", color_effect, Liquid_level);
INSTANTIATE_EFFECT("hold_fill", color_effect, Hold_fill);
INSTANTIATE_EFFECT("scan_reveal", color_effect, Scan_reveal);

// --- [TEXTURES]

INSTANTIATE_KERNEL("image_control_merge", image_effect, Control_merge);
INSTANTIATE_KERNEL("image_content_merge", image_effect, Content_merge);
INSTANTIATE_KERNEL("image_pointer_light", image_effect, Pointer_light);
INSTANTIATE_KERNEL("image_contrast_veil", image_effect, Contrast_veil<Veil_light::sampled>);
INSTANTIATE_KERNEL("image_mapped_contrast_veil", image_effect, Contrast_veil<Veil_light::mapped>);
INSTANTIATE_KERNEL("image_spotlight", image_effect, Spotlight<Site>);
INSTANTIATE_KERNEL("image_layer_spotlight", image_effect, Spotlight<Layer_site>);
INSTANTIATE_KERNEL("image_selection_ants", image_effect, Selection_ants);
INSTANTIATE_KERNEL("image_voice_orb", image_effect, Voice_orb);
INSTANTIATE_KERNEL("image_pixel_loupe", image_effect, Pixel_loupe);
INSTANTIATE_KERNEL("image_liquid_level", image_effect, Liquid_level);
INSTANTIATE_KERNEL("image_hold_fill", image_effect, Hold_fill);
INSTANTIATE_KERNEL("image_scan_reveal", image_effect, Scan_reveal);

[[kernel]] void selection_ants_field(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float> distance [[texture(1)]],
    const metal::texture2d<float> source [[texture(2)]],
    constant shader_effect_frame& frame [[buffer(0)]],
    constant Selection_ants& ants [[buffer(1)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const Selection_ants selection = ants;
    const float2 uv = (float2(pixel) + 0.5F) / float2(output.get_width(), output.get_height());
    const float4 backdrop = metal::is_null_texture(source) ? float4(0.0F) : display_decoded_premultiplied(source.sample(linear, uv), frame.encoding);
    const float4 edge = selection.edge((float2(pixel) + 0.5F) * frame.pixel, distance.sample(linear, uv).r, frame.pixel);
    output.write(display_encoded_premultiplied(over(edge, backdrop), frame.encoding), pixel);
}
