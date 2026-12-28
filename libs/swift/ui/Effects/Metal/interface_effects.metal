#include <metal_stdlib>

#include "effect.h"
#include "graphics/effects/coverage.h"
#include "graphics/effects/glass.h"
#include "graphics/effects/interface.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/fields/lines.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/random/sequences.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto composited(const Site at, const float4 overlay) -> half4 { return at.shown(blend_normal_premul(at.linear(at.color), overlay)); }

static inline auto falloff(const float fraction, const float power) -> float { return coverage_falloff(1.0F - metal::smoothstep(0.0F, 1.0F, fraction), power); }

// --- [MERGING]

struct Merged_shape {
    Field_contour contour;
    float4 material;
    float weight;
};

template <typename Material>
[[gnu::always_inline]] static inline auto merged(const Site at, const shader_control_merge record, const Material material) -> Merged_shape {
    const device shader_merge_region* const regions = at.items<shader_merge_region>();
    const float2 point = at.position - at.bounds.xy;
    const float farthest = metal::max(record.rim, at.pixel) + 3.0F * record.radius;
    const auto share = [&](const float lead) { return record.radius > 0.0F ? metal::exp(lead / record.radius) : float(lead == 0.0F); };
    const Merged_shape sum = fold(Steps<shader_most_regions>(record.regions), Merged_shape{{farthest, float2(0.0F)}, float4(0.0F), 0.0F}, [&](const uint index, const Merged_shape held) {
        const shader_region region = regions[index].region;
        const auto nearby = [&]() -> Merged_shape {
            const Field_contour own = region_contour(point, region);
            const float nearest = metal::min(held.contour.distance, own.distance);
            const float added = share(nearest - own.distance);
            const float kept = share(nearest - held.contour.distance);
            const auto joined = [&]() -> Merged_shape {
                return {{nearest, kept * held.contour.slope + added * own.slope}, kept * held.material + added * material(index, own), kept * held.weight + added};
            };
            return nearest - own.distance >= -record.support ? joined() : held;
        };
        return region_reach(point, region.rectangle) <= metal::max(held.contour.distance, 0.0F) + record.support ? nearby() : held;
    });
    const float distance = sum.contour.distance - (sum.weight > 0.0F ? record.radius * metal::log(sum.weight) : 0.0F);
    return {{distance, safe_normalize(sum.contour.slope)}, sum.material * safe_div(1.0F, sum.weight), sum.weight};
}

template <typename Material>
[[gnu::always_inline]] static inline auto merged_control(const Site at, const shader_control_merge record, const Material material) -> half4 {
    const Merged_shape shape = merged(at, record, material);
    const float4 base = at.linear(at.color);
    const auto lit = [&] {
        const Glass_form form = beveled(shape.contour, metal::max(record.radius, 4.0F * at.pixel), record.relief, at.pixel);
        const auto lamps = reinterpret_cast<const device shader_finish_light*>(at.items<shader_merge_region>() + record.regions);
        const Illumination light{record.room, lamps};
        const float3 normal = form.surface.normal;
        const float3 toward = record.room.lamps > 0U ? lamps[0].direction.xyz : float3(0.0F, 0.0F, 1.0F);
        const float diffuse = metal::saturate(metal::dot(normal, toward)) / toward.z;
        const float4 body = float4(shape.material.rgb * diffuse, shape.material.a) * form.coverage;
        const float4 rim = premultiply(record.rim_color, outline_coverage(form.distance, record.rim, at.pixel) * light.edge(form.slope));
        const float3 gloss = record.relief > 0.0F ? form.coverage * shape.material.a * light.reflected(normal, record.index, form.slope_variance) : float3(0.0F);
        return lit_matter(at.encoding, blend_normal_premul(blend_normal_premul(base, body), rim), gloss);
    };
    return shape.weight > 0.0F ? lit() : at.color;
}

struct Control_merge {
    shader_control_merge record;

    auto operator()(const Site at) const -> half4 {
        return merged_control(at, record, [regions = at.items<shader_merge_region>()](const uint index, const Field_contour) { return premultiply(regions[index].fill); });
    }
};

struct Content_merge {
    shader_control_merge record;

    [[gnu::always_inline]] auto operator()(const Layer_site at) const -> half4 {
        const Site site = at;
        const float2 local = site.position - site.bounds.xy;
        const auto material = [&](const uint index, const Field_contour contour) {
            const float4 rectangle = site.items<shader_merge_region>()[index].region.rectangle;
            const float2 anchor = metal::clamp(contour.distance > 0.0F ? local - contour.slope * (contour.distance + site.pixel) : local, rectangle.xy, rectangle.xy + rectangle.zw);
            return site.linear(at.clamped(site.bounds.xy + local + metal::clamp(anchor - local, -record.reach, record.reach)));
        };
        return swiftui_contains(site.position, site.bounds) ? merged_control(site, record, material) : half4(0.0H);
    }
};

// --- [ATTENTION]

struct Pointer_light {
    shader_pointer_light record;

    auto operator()(const Site at) const -> half4 {
        const float2 point = at.position - at.bounds.xy;
        const float distance = region_contour(point, {float4(0.0F, 0.0F, at.bounds.zw), record.radii}).distance;
        const float border = outline_coverage(distance, record.border, at.pixel);
        const float fill = shape_coverage(distance, at.pixel);
        const float intensity = record.presence * falloff(metal::fast::length(point - record.position) / record.radius, record.falloff);
        return composited(at, premultiply(record.color, intensity * metal::mix(fill * record.fill, 1.0F, border)));
    }
};

struct Contrast_veil {
    shader_contrast_veil record;

    [[gnu::always_inline]] auto luminance(const Layer_site at, const half4 center) const -> float {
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
        return record.mapped != 0U ? mapped() : sampled();
    }

    auto veiled(const Site at, const half4 current, const float luminance) const -> half4 {
        const float background = metal::max(luminance, 0.0F);
        const auto veil = [&] {
            const float target = record.pole == 0.0F ? record.dark : record.light;
            const float factor = metal::saturate(safe_div(target - background, record.pole - background));
            const float gap = metal::min(background - record.dark, record.light - background);
            const float fade = record.softness > 0.0F ? metal::smoothstep(0.0F, record.softness, gap) : 1.0F;
            return at.shown(blend_normal_premul(at.linear(current), premultiply(float4(float3(record.pole), 1.0F), metal::min(record.limit, factor) * fade)));
        };
        return background > record.dark && background < record.light ? veil() : current;
    }

    [[gnu::always_inline]] auto operator()(const Layer_site at) const -> half4 {
        const auto shade = [&] {
            const half4 center = at.center();
            return record.limit > 0.0F ? veiled(at.site, center, luminance(at, center)) : center;
        };
        return swiftui_contains(at.site.position, at.site.bounds) ? shade() : half4(0.0H);
    }
};

template <typename Source>
struct Spotlight {
    shader_spotlight record;

    auto shade(const Site at, const half4 original) const -> half4 {
        const device shader_region* const regions = at.items<shader_region>();
        const float2 point = at.position - at.bounds.xy;
        const float4 current = at.linear(original);
        const float distance = fold(Steps<shader_most_regions>(record.regions), metal::max3(record.feather, record.rim, at.pixel), [&](const uint index, const float held) {
            return region_reach(point, regions[index].rectangle) < metal::max(held, 1e-4F) ? metal::min(held, region_contour(point, regions[index]).distance) : held;
        });
        const float outside = 1.0F - falloff(distance / metal::max(record.feather, at.pixel), record.falloff);
        const float3 resting = metal::mix(current.rgb, float3(rec709_luma(current.rgb)), record.desaturation * outside);
        const float rim = record.rim > 0.0F && distance > 0.0F ? falloff(distance / record.rim, record.falloff) : 0.0F;
        const float4 dimmed = blend_normal_premul(float4(resting, current.a), premultiply(record.dim, outside));
        return at.shown(blend_normal_premul(dimmed, premultiply(record.rim_color, rim)));
    }

    [[gnu::always_inline]] auto operator()(const Source source) const -> half4 {
        const Site at = source;
        const half4 original = source.center();
        return swiftui_contains(at.position, at.bounds) && (record.dim.a > 0.0F || record.rim_color.a > 0.0F || record.desaturation > 0.0F) ? shade(at, original) : original;
    }
};

struct Selection_ants {
    shader_selection_ants record;

    auto edge(const float2 at, const float sampled, const float pixel) const -> float4 {
        const float distance = record.range > 0.0F ? (2.0F * sampled - 1.0F) * record.range : sampled;
        const float dash = metal::max(pixel, record.dash);
        const float second = shading::strip_coverage(((at.x + at.y) * M_SQRT1_2_F - record.phase) / (2.0F * dash), M_SQRT1_2_F * pixel / dash, 0.5F);
        return outline_coverage(distance, record.width, pixel) * metal::mix(premultiply(record.first), premultiply(record.second), second);
    }

    auto operator()(const Site at) const -> half4 {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        return composited(at, edge(at.position, float(at.image.sample(linear, at.uv()).r), at.pixel));
    }
};

struct Voice_orb {
    shader_voice_orb record;

    auto fluid(const float3 at, const float2 loop) const -> float3 {
        const float radius = metal::length(at);
        const float2 around = rotation(record.swirl * (1.0F + record.agitation) * (1.0F - radius) + loop.y) * at.xz;
        const float3 spun = record.frequency * (1.0F + record.agitation) * float3(around.x, at.y, around.y);
        const float3 drift(0.0F, loop);
        const float2 waves(gradient_noise(spun + drift, record.seed), gradient_noise(spun.yzx - drift, branch(record.seed, 1U)));
        const float2 across = waves * safe_div(record.turbulence, record.sheet);
        const float2 sheets = record.sheet > 0.0F ? metal::exp(-across * across) : float2(0.0F);
        const float3 shells = metal::saturate(1.0F - metal::abs(2.0F * radius - float3(0.0F, 1.0F, 2.0F)));
        const float energy = record.resting + record.level + metal::dot(float3(record.bands), shells);
        const float3 ribbons = record.ribbon.rgb * (record.ribbon.a * record.ribbon_gain * sheets.x * sheets.y);
        return record.haze * record.color.rgb + energy * (0.5F * (sheets.x + sheets.y) * record.color.rgb + ribbons);
    }

    auto operator()(const Site at) const -> half4 {
        const float radius = metal::max(at.pixel, 0.5F * metal::min(at.bounds.z, at.bounds.w) - record.rim);
        const float2 position = at.centered() / radius;
        const float distance = (metal::length(position) - 1.0F) * radius;
        const float coverage = shape_coverage(distance, at.pixel);
        const float halo = record.color.a * record.halo_gain * (record.resting + record.level)
                           * sdf_analytic_shadow(metal::max(distance, 0.0F), metal::max(record.rim / float(shader_shadow_deviations), at.pixel)) * (1.0F - coverage);
        const auto body = [&]() -> Lit_matter {
            const float facing = metal::sqrt(metal::max(1.0F - metal::length_squared(position), 0.0F));
            const float step = 2.0F * facing / float(shader_orb_steps);
            const float kept = metal::exp(-record.depth * step);
            const float2 loop = bearing(math_tau * record.phase);
            const float offset = sample_sequence(as_type<uint2>(int2(at.position / at.pixel)), 0U, record.seed)(0U).scalar();
            const float4 marched = fold(Steps<shader_orb_steps>(), float4(0.0F, 0.0F, 0.0F, 1.0F), [&](const uint index, const float4 held) {
                const float3 place(position, facing - step * (float(index) + offset));
                return float4(held.rgb + held.a * (1.0F - kept) * fluid(place, loop), held.a * kept);
            });
            const float opacity = metal::mix(record.opacity.y, record.opacity.x, marched.a) * record.color.a;
            const Illumination light{record.room, at.items<shader_finish_light>()};
            const float variance = metal::min(at.pixel / (radius * metal::max(facing, at.pixel / radius)), 1.0F);
            const float3 gloss = light.reflected(safe_normalize(float3(position, metal::max(facing, FLT_EPSILON))), record.index, variance * variance / 12.0F);
            return {coverage * float4(record.emission * record.color.a * marched.rgb, opacity), coverage * record.color.a * gloss};
        };
        const auto drawn = [&] {
            const Lit_matter orb = coverage > 0.0F ? body() : Lit_matter{float4(0.0F), float3(0.0F)};
            return lit_matter(at.encoding, blend_normal_premul(at.linear(at.color), orb.matter), orb.light + halo * record.color.rgb);
        };
        return coverage > 0.0F || halo > float(HALF_EPSILON) ? drawn() : at.color;
    }
};

// --- [CONTROLS]

struct Pixel_loupe {
    shader_pixel_loupe record;

    [[gnu::always_inline]] auto operator()(const Layer_site at) const -> half4 {
        const Site site = at;
        const float pixel = site.pixel;
        const float2 local = site.position - site.bounds.xy;
        const float coverage = shape_coverage(region_contour(local, record.region).distance, pixel);
        const half4 current = at.center();
        const auto magnified = [&] {
            const float2 grid = (record.center + (local - record.anchor) / record.zoom) / pixel;
            const float2 cell = metal::floor(grid);
            const float2 low = metal::min(float2(pixel * 0.5F), site.bounds.zw * 0.5F);
            const half4 color = at.layer.sample(site.bounds.xy + metal::clamp((cell + 0.5F) * pixel, low, site.bounds.zw - low));
            const float2 fraction = grid - cell;
            const float2 edge = metal::min(fraction, 1.0F - fraction) * (pixel * record.zoom);
            const float line = (1.0F - metal::smoothstep(0.0F, pixel, metal::min(edge.x, edge.y))) * metal::smoothstep(record.onset.x, record.onset.y, record.zoom);
            const bool marked = metal::all(cell == metal::floor(record.center / pixel) + record.marked);
            const float4 inside = blend_normal_premul(site.linear(color), premultiply(marked ? record.mark : record.grid, line));
            return site.shown(metal::mix(site.linear(current), inside, coverage));
        };
        return coverage > 0.0F && swiftui_contains(site.position, site.bounds) ? magnified() : current;
    }
};

struct Liquid_level {
    shader_liquid_level record;

    auto operator()(const Site at) const -> half4 {
        const float2 point = at.position - at.bounds.xy;
        const float mask = shape_coverage(region_contour(point, record.region).distance, at.pixel);
        const float amount = record.value;
        const auto filled = [&] {
            const float2 extent = metal::max(record.region.rectangle.zw, 1e-4F);
            const float2 uv = metal::saturate((point - record.region.rectangle.xy) / extent);
            const float4 fill = metal::mix(record.top, record.bottom, metal::smoothstep(1.0F - amount, 1.0F, uv.y));
            const auto liquid = [&] {
                const float2 loop = bearing(math_tau * record.phase.x);
                const float noise = record.noise > 0.0F && record.amplitude > 0.0F ? record.noise * gradient_noise(float3(uv.x * metal::max(record.waves.x, record.waves.y), loop), record.seed) : 0.0F;
                const float climbed = record.meniscus * metal::exp(-safe_div(metal::min(uv.x, 1.0F - uv.x) * extent.x, record.meniscus));
                const auto below = [&](const float2 waves, const float2 phase, const float height) {
                    const float2 share = safe_div(waves.yx, float2(waves.x + waves.y), float2(0.5F));
                    const float2 turn = 2.0F * (waves * uv.x + phase + noise);
                    const float freedom = 4.0F * amount * (1.0F - amount) * height;
                    const float rise = freedom * ((uv.x - 0.5F) * record.tilt + record.amplitude * metal::dot(metal::sinpi(turn), share) - climbed);
                    const float slope = freedom * (record.tilt + math_tau * record.amplitude * metal::dot(waves * metal::cospi(turn), share)) / extent.x;
                    return ((1.0F - amount - uv.y) * extent.y + rise) * metal::rsqrt(1.0F + slope * slope);
                };
                const float front = below(record.waves, record.phase, 1.0F);
                const float behind = below(record.waves.yx, record.back_phase, record.back.x);
                const float glow = record.crest * record.rim.a * metal::exp(metal::min(front, 0.0F) / metal::max(record.amplitude + record.meniscus, at.pixel));
                const float4 far_layer = premultiply(record.top, record.back.y * shape_coverage(behind, at.pixel));
                const float4 near_layer = premultiply(float4(fill.rgb + record.rim.rgb * glow, fill.a), shape_coverage(front, at.pixel));
                const float4 rim = premultiply(record.rim, outline_coverage(front, metal::max(at.pixel, 1.0F), at.pixel));
                return blend_normal_premul(far_layer, blend_normal_premul(near_layer, rim));
            };
            return composited(at, (amount < 1.0F ? liquid() : premultiply(fill)) * mask);
        };
        return amount > 0.0F && mask > 0.0F ? filled() : at.color;
    }
};

struct Hold_fill {
    shader_hold_fill record;

    auto operator()(const Site at) const -> half4 {
        const float2 local = at.position - at.bounds.xy;
        const float distance = region_contour(local, record.region).distance;
        const float radial = metal::fast::length(local - record.press) - record.radius;
        const float mask = shape_coverage(distance, at.pixel);
        const float fill = record.progress <= 0.0F ? 0.0F : record.progress >= 1.0F ? mask : shape_coverage(metal::max(distance, radial), at.pixel);
        const float active = float(record.progress > 0.0F && record.progress < 1.0F);
        const float rim = active * outline_coverage(radial, record.edge, at.pixel) * mask;
        const float wake = record.wake.x > 0.0F ? active * metal::exp(-metal::max(-radial, 0.0F) / record.wake.x) * fill : 0.0F;
        const float4 body = float4(record.fill.rgb + record.rim.rgb * (record.wake.y * wake), record.fill.a);
        return composited(at, blend_normal_premul(premultiply(body, fill), premultiply(record.rim, rim)));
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
                return blend_normal_premul(premultiply(record.tint, tint), premultiply(record.color, guide * record.guides)) * decay;
            };
            const float active = metal::smoothstep(0.0F, record.fade, 1.0F - record.progress);
            const float4 crest = premultiply(record.color, metal::saturate(band * (record.base + edge)));
            return composited(at, blend_normal_premul(decay > 0.0F ? wake() : float4(0.0F), crest) * active);
        };
        return record.progress > 0.0F && record.progress < 1.0F ? revealed() : at.color;
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_IMAGE_EFFECT("control_merge", half4, Control_merge);
INSTANTIATE_IMAGE_EFFECT("content_merge", SwiftUI::Layer, Content_merge);
INSTANTIATE_IMAGE_EFFECT("pointer_light", half4, Pointer_light);
INSTANTIATE_IMAGE_EFFECT("contrast_veil", SwiftUI::Layer, Contrast_veil);
INSTANTIATE_IMAGE_EFFECT("spotlight", SwiftUI::Layer, Spotlight<Layer_site>);
INSTANTIATE_IMAGE_EFFECT("spotlight_color", half4, Spotlight<Site>);
INSTANTIATE_EFFECT("selection_ants", half4, Selection_ants);
INSTANTIATE_IMAGE_EFFECT("voice_orb", half4, Voice_orb);
INSTANTIATE_IMAGE_EFFECT("pixel_loupe", SwiftUI::Layer, Pixel_loupe);
INSTANTIATE_IMAGE_EFFECT("liquid_level", half4, Liquid_level);
INSTANTIATE_IMAGE_EFFECT("hold_fill", half4, Hold_fill);
INSTANTIATE_IMAGE_EFFECT("scan_reveal", half4, Scan_reveal);

[[kernel]] void selection_ants_field(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float> distance [[texture(1)]],
    const metal::texture2d<float> source [[texture(2)]],
    constant shader_effect_frame& frame [[buffer(0)]],
    constant Selection_ants& ants [[buffer(1)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const Selection_ants selection = ants;
    const float2 center = float2(pixel) + 0.5F;
    const float2 uv = center / float2(output.get_width(), output.get_height());
    const float4 backdrop = metal::is_null_texture(source) ? float4(0.0F) : display_decoded_premultiplied(source.sample(linear, uv), frame.encoding);
    const float4 edge = selection.edge(center * frame.pixel, distance.sample(linear, uv).r, frame.pixel);
    output.write(display_encoded_premultiplied(blend_normal_premul(backdrop, edge), frame.encoding), pixel);
}
