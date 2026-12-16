#include <metal_stdlib>

#include "effect.h"
#include "graphics/effects/interface.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/optics.h"

// --- [TYPES] ---------------------------------------------------------------------------

enum class Veil_light : uint { sampled, mapped };

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant float merge_cutoff = 0.00025F;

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

// --- [REGIONS]

template <typename Material>
static inline auto merged_control(const Site at, const shader_control_merge record, const Material material) -> float4 {
    const device shader_merge_region* const regions = at.items<shader_merge_region>();
    const float2 point = at.position - at.bounds.xy;
    const float negligible = -metal::log(merge_cutoff);
    const auto share = [&](const float lead) { return record.radius > 0.0F ? metal::exp(lead / metal::max(record.radius, 1e-4F)) : float(lead >= -1e-4F); };
    const auto blended = [&](const Merge_field field) {
        const float4 color = field.material / field.weight;
        const float2 gradient = field.gradient / field.weight;
        const float distance = field.nearest - record.radius * metal::log(field.weight);
        const float3 shaded = color.rgb * (1.0F + 0.12F * metal::dot(gradient, float2(0.6F, 0.8F)));
        return over(premultiply(record.rim_color, sdf_aa_stroke(distance, record.rim, at.pixel)), float4(shaded, color.a) * sdf_aa_fill(distance, at.pixel));
    };
    return regions_folded(
        record.regions,
        Merge_field{float4(0.0F), float2(0.0F), metal::max(record.rim, at.pixel) + 3.0F * record.radius, 0.0F},
        [&](const uint index, const Merge_field held) {
            const auto merged = [&] {
                const Field_contour contour = region_contour(point, regions[index].region);
                const float nearest = metal::min(held.nearest, contour.distance);
                const float weight = share(nearest - contour.distance);
                const float kept = share(nearest - held.nearest);
                const auto joined = [&]() -> Merge_field {
                    return {kept * held.material + weight * material(regions[index], contour), kept * held.gradient + weight * contour.slope, nearest, kept * held.weight + weight};
                };
                return weight > merge_cutoff ? joined() : held;
            };
            return region_reach(point, regions[index].region.rectangle) <= metal::max(held.nearest, 0.0F) + negligible * record.radius ? merged() : held;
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

struct Spotlight {
    shader_spotlight record;

    auto operator()(const Site at) const -> half4 {
        const device shader_region* const regions = at.items<shader_region>();
        const float2 point = at.position - at.bounds.xy;
        const float4 current = at.linear(at.color);
        const float distance = regions_folded(
            record.regions,
            metal::max3(record.feather, record.rim, at.pixel),
            [&](const uint index, const float held) {
                return region_reach(point, regions[index].rectangle) < metal::max(held, 1e-4F) ? metal::min(held, region_distance(point, regions[index])) : held;
            },
            [](const float held) { return held; });
        const float outside = metal::smoothstep(0.0F, metal::max(record.feather, at.pixel), distance);
        const float3 resting = metal::mix(current.rgb, float3(rec709_luma(current.rgb)), record.desaturation * outside);
        const float rim = float(distance > 0.0F) * (1.0F - metal::smoothstep(0.0F, metal::max(record.rim, 1e-4F), distance));
        return at.shown(over(premultiply(record.rim_color, rim), over(premultiply(record.dim, outside), float4(resting, current.a))));
    }
};

struct Layer_spotlight {
    Spotlight spotlight;

    auto operator()(const Layer_site at) const -> half4 {
        const Site site = at;
        const Site lit{site.bounds, site.position, site.pixel, site.encoding, at.center(), site.slope, site.colors, site.payload, site.image};
        return swiftui_contains(site.position, site.bounds) ? spotlight(lit) : half4(0.0H);
    }
};

// --- [CONTROLS]

struct Pointer_light {
    shader_pointer_light record;

    auto operator()(const Site at) const -> half4 {
        const float2 point = at.position - at.bounds.xy;
        const float presence = metal::smoothstep(0.0F, 1.0F, record.presence);
        const float distance = region_distance(point, {float4(0.0F, 0.0F, at.bounds.zw), record.radii});
        const float border = sdf_aa_stroke(distance, record.border, at.pixel);
        const float fill = sdf_aa_fill(distance, at.pixel);
        const float intensity = presence * (1.0F - metal::smoothstep(0.0F, metal::max(record.radius, 0.5F), metal::length(point - record.position)));
        return composited(at, premultiply(record.color, intensity * metal::mix(fill * record.fill, 1.0F, border)));
    }
};

template <Veil_light Light>
struct Contrast_veil {
    shader_contrast_veil record;

    auto luminance(const Layer_site at) const -> float {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        const float2 blur = float2(record.blur, 0.0F);
        const auto mapped = [&] {
            const float2 history = float2(at.site.image.sample(linear, at.site.uv()).rg);
            return metal::mix(history.x, history.y, record.history);
        };
        const auto around = [&](const auto... offset) { return (... + straight_luma(at.site.linear(at.tap(offset)))); };
        return Light == Veil_light::mapped ? mapped() : 0.4F * around(float2(0.0F)) + 0.15F * around(-blur, blur, -blur.yx, blur.yx);
    }

    auto veiled(const Site at, const half4 current, const float luminance) const -> half4 {
        const float background = metal::max(luminance, 0.0F);
        const bool darken = (record.text + 0.05F) * (record.text + 0.05F) >= 0.05F * 1.05F;
        const float desired = darken ? (record.text + 0.05F) / record.ratio - 0.05F : (record.text + 0.05F) * record.ratio - 0.05F;
        const float polarity = float(!darken);
        const float factor = metal::saturate((desired - background) / (polarity - background + (darken ? -1e-5F : 1e-5F)));
        const float needed = darken ? background - desired : desired - background;
        const float fade = record.softness > 0.0F ? metal::smoothstep(0.0F, record.softness, needed) : float(needed > 0.0F);
        return at.shown(over(premultiply(float4(float3(polarity), 1.0F), metal::min(record.limit, factor) * fade), at.linear(current)));
    }

    auto operator()(const Layer_site at) const -> half4 { return swiftui_contains(at.site.position, at.site.bounds) ? veiled(at, at.center(), luminance(at)) : half4(0.0H); }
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
        const float distance = (metal::sqrt(sq) - 1.0F) * radius;
        const float coverage = sdf_aa_fill(distance, at.pixel);
        const float halo = sdf_analytic_shadow(metal::max(0.0F, distance), record.rim) * (1.0F - coverage) * (0.3F + 0.7F * record.level);
        const auto lit = [&] {
            const float facing = metal::sqrt(metal::max(0.0F, 1.0F - sq));
            const float3 normal = float3(position, facing);
            const float3 sample = normal * (2.0F + 3.0F * record.agitation) + float3(0.0F, -record.phase, 0.5F * record.phase);
            const float turbulence = 0.68F * gradient_noise(sample, 71U) + 0.32F * gradient_noise(sample * 2.1F + 0.17F, 79U);
            const float ripples = metal::sinpi(3.0F * normal.y + record.phase + turbulence) * (record.bands.y + 0.25F * record.bands.x);
            const float bloom = 0.45F + 0.48F * record.level + 0.22F * turbulence + 0.18F * ripples;
            const float rim = fresnel_schlick(facing, 0.04F) * (0.24F + 0.45F * record.level + 0.20F * record.bands.z);
            return composited(at, premultiply(float4(record.color.rgb * (bloom + rim) + float3(rim * 0.25F), record.color.a), coverage + halo));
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
            const float2 edge = metal::min(metal::fract(grid), 1.0F - metal::fract(grid)) * (pixel * record.zoom);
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
        const float2 local = point - record.region.rectangle.xy;
        const float2 extent = metal::max(record.region.rectangle.zw, 1e-4F);
        const float2 uv = local / extent;
        const float amount = record.value;
        const float attenuate = 4.0F * amount * (1.0F - amount);
        const float2 ripple =
            float2(wave_level(rasm_metal_wave_profile_code_sine, 1.65F * uv.x + record.phase), wave_level(rasm_metal_wave_profile_code_sine, 2.8F * uv.x - 0.7F * record.phase + 0.23F));
        const float tilt = (uv.x - 0.5F) * record.tilt;
        const float wave = metal::dot(2.0F * ripple - 1.0F, float2(0.67F, 0.33F)) * record.amplitude;
        const float wall = metal::min(uv.x, 1.0F - uv.x) * extent.x;
        const float meniscus = attenuate * record.meniscus * metal::exp(-metal::max(wall, 0.0F) / metal::max(2.0F * at.pixel, 0.5F));
        const float wet = (1.0F - amount) * extent.y + attenuate * (tilt + wave) - meniscus - local.y;
        const float fluid = amount <= 0.0F ? 0.0F : amount >= 1.0F ? 1.0F : sdf_aa_fill(wet, at.pixel);
        const float mask = sdf_aa_fill(region_distance(point, record.region), at.pixel);
        const float lip = float(amount > 0.0F && amount < 1.0F) * sdf_aa_stroke(wet, at.pixel, at.pixel);
        const float4 fill = metal::mix(record.top, record.bottom, metal::smoothstep(1.0F - amount, 1.0F + at.pixel, uv.y));
        return composited(at, over(premultiply(record.rim, mask * lip), premultiply(fill, mask * fluid)));
    }
};

struct Hold_fill {
    shader_hold_fill record;

    auto operator()(const Site at) const -> half4 {
        const float2 local = at.position - at.bounds.xy;
        const float distance = region_distance(local, record.region);
        const float radial = metal::length(local - record.press) - record.radius;
        const float mask = sdf_aa_fill(distance, at.pixel);
        const float fill = record.progress <= 0.0F ? 0.0F : record.progress >= 1.0F ? mask : sdf_aa_fill(metal::max(distance, radial), at.pixel);
        const float rim = float(record.progress > 0.0F && record.progress < 1.0F) * sdf_aa_stroke(radial, record.edge, at.pixel) * mask;
        return composited(at, over(premultiply(record.rim, rim), premultiply(record.fill, fill)));
    }
};

struct Scan_reveal {
    shader_scan_reveal record;

    auto operator()(const Site at) const -> half4 {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        constexpr metal::sampler nearest(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::nearest);
        const float2 uv = at.uv();
        const float span = metal::dot(metal::abs(record.axis), at.bounds.zw);
        const float wave = metal::mix(-record.width, span + record.width, record.progress);
        const float distance = wave - (metal::dot(at.centered(), record.axis) + 0.5F * span);
        const float band = 1.0F - metal::smoothstep(record.width * 0.25F, record.width, metal::abs(distance));
        const float edge = float(at.image.sample(linear, uv).r);
        const float region = float(at.image.sample(nearest, uv).g);
        const float2 coordinate = (at.position - at.bounds.xy) / record.grid;
        const float2 grid = metal::min(metal::fract(coordinate), 1.0F - metal::fract(coordinate)) * record.grid;
        const float guide = 1.0F - metal::smoothstep(0.0F, at.pixel, metal::min(grid.x, grid.y));
        const float decay = metal::exp(-metal::max(distance, 0.0F) / record.decay) * metal::smoothstep(0.0F, record.width, distance);
        const float tint = 0.35F * metal::fract(region * 77.0F) + 0.30F * guide;
        const float active = float(record.progress > 0.0F) * (1.0F - metal::smoothstep(0.92F, 1.0F, record.progress));
        return composited(at, premultiply(record.color, active * metal::saturate(band * (0.2F + edge) + decay * tint)));
    }
};

// --- [COMPOSITION] ---------------------------------------------------------------------

template [[host_name("control_merge")]] [[stitchable]] decltype(color_effect<Control_merge>) color_effect<Control_merge>;
template [[host_name("content_merge")]] [[stitchable]] decltype(layer_effect<Content_merge>) layer_effect<Content_merge>;
template [[host_name("pointer_light")]] [[stitchable]] decltype(color_effect<Pointer_light>) color_effect<Pointer_light>;
template [[host_name("contrast_veil")]] [[stitchable]] decltype(layer_effect<Contrast_veil<Veil_light::sampled>>) layer_effect<Contrast_veil<Veil_light::sampled>>;
template [[host_name("mapped_contrast_veil")]] [[stitchable]] decltype(layer_effect<Contrast_veil<Veil_light::mapped>>) layer_effect<Contrast_veil<Veil_light::mapped>>;
template [[host_name("spotlight")]] [[stitchable]] decltype(color_effect<Spotlight>) color_effect<Spotlight>;
template [[host_name("layer_spotlight")]] [[stitchable]] decltype(layer_effect<Layer_spotlight>) layer_effect<Layer_spotlight>;
template [[host_name("selection_ants")]] [[stitchable]] decltype(color_effect<Selection_ants>) color_effect<Selection_ants>;
template [[host_name("voice_orb")]] [[stitchable]] decltype(color_effect<Voice_orb>) color_effect<Voice_orb>;
template [[host_name("pixel_loupe")]] [[stitchable]] decltype(layer_effect<Pixel_loupe>) layer_effect<Pixel_loupe>;
template [[host_name("liquid_level")]] [[stitchable]] decltype(color_effect<Liquid_level>) color_effect<Liquid_level>;
template [[host_name("hold_fill")]] [[stitchable]] decltype(color_effect<Hold_fill>) color_effect<Hold_fill>;
template [[host_name("scan_reveal")]] [[stitchable]] decltype(color_effect<Scan_reveal>) color_effect<Scan_reveal>;

// --- [TEXTURES]

template [[host_name("image_control_merge")]] [[kernel]] decltype(image_effect<Control_merge>) image_effect<Control_merge>;
template [[host_name("image_content_merge")]] [[kernel]] decltype(image_effect<Content_merge>) image_effect<Content_merge>;
template [[host_name("image_pointer_light")]] [[kernel]] decltype(image_effect<Pointer_light>) image_effect<Pointer_light>;
template [[host_name("image_contrast_veil")]] [[kernel]] decltype(image_effect<Contrast_veil<Veil_light::sampled>>) image_effect<Contrast_veil<Veil_light::sampled>>;
template [[host_name("image_mapped_contrast_veil")]] [[kernel]] decltype(image_effect<Contrast_veil<Veil_light::mapped>>) image_effect<Contrast_veil<Veil_light::mapped>>;
template [[host_name("image_spotlight")]] [[kernel]] decltype(image_effect<Spotlight>) image_effect<Spotlight>;
template [[host_name("image_layer_spotlight")]] [[kernel]] decltype(image_effect<Layer_spotlight>) image_effect<Layer_spotlight>;
template [[host_name("image_selection_ants")]] [[kernel]] decltype(image_effect<Selection_ants>) image_effect<Selection_ants>;
template [[host_name("image_voice_orb")]] [[kernel]] decltype(image_effect<Voice_orb>) image_effect<Voice_orb>;
template [[host_name("image_pixel_loupe")]] [[kernel]] decltype(image_effect<Pixel_loupe>) image_effect<Pixel_loupe>;
template [[host_name("image_liquid_level")]] [[kernel]] decltype(image_effect<Liquid_level>) image_effect<Liquid_level>;
template [[host_name("image_hold_fill")]] [[kernel]] decltype(image_effect<Hold_fill>) image_effect<Hold_fill>;
template [[host_name("image_scan_reveal")]] [[kernel]] decltype(image_effect<Scan_reveal>) image_effect<Scan_reveal>;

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
