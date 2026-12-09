#include "metal/shaders/optics/flares.h"
#include "metal/shaders/shared/fields.h"
#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/iris.h"
#include "metal/shaders/shared/noise.h"
#include "metal/shaders/shared/projections.h"
#include "metal/shaders/shared/sampling.h"
#include "metal/shaders/shared/shader_types.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ANCHORS]

inline auto anchor_point(const Anchor_parameters anchor) -> Optional<Projected> {
    const Optional<Projected> source = anchor.projected == 0U    ? Optional<Projected>{{float2(anchor.position), INFINITY}, true}
                                       : anchor.target.w != 0.0F ? camera_pixel(anchor.camera, float4(anchor.target).xyz)
                                                                 : distant(anchor.camera, float4(anchor.target).xyz);
    return {source.value, source.has_value && metal::all(metal::isfinite(source.value.point)) && !metal::isnan(source.value.depth)};
}

inline auto anchor_hidden(const metal::texture2d<float, metal::access::read> depth, const int2 pixel, const float source) -> bool {
    return metal::all(pixel >= 0 && pixel < int2(uint2(depth.get_width(), depth.get_height()))) && depth.read(uint2(pixel)).r < source;
}

// --- [ELEMENTS]

inline auto flare_color(const metal::texture2d<float, metal::access::read> table, const uint element, const float tone) -> float3 {
    const uint count = table.get_width() / 5U;
    const float4 color = ramp_sample(table, element * count, count, 0.0F, tone);
    return color.rgb * color.a;
}

inline auto flare_hotspot(constant Flare_layer& parameters, const metal::texture2d<float, metal::access::read> table, const float2 offset, const float side) -> float3 {
    const float reach = metal::length(offset);
    const float coverage = metal::min(field_coverage((reach - parameters.hotspot_size) * side, parameters.hotspot_band), 2.0F * parameters.hotspot_size * side / parameters.hotspot_band);
    return coverage > 0.0F ? coverage * flare_color(table, 0U, metal::min(reach / parameters.hotspot_size, 1.0F)) : float3(0.0F);
}

inline auto flare_starburst(constant Flare_layer& parameters, const metal::texture2d<float, metal::access::read> table, const float2 offset, const uint field) -> float3 {
    const float share = metal::length(offset) / parameters.starburst_length;
    if (!(share < 1.0F)) {
        return float3(0.0F);
    }
    float cosine = 0.0F;
    const float sine = metal::sincos(metal::atan2(offset.y, offset.x), cosine);
    const float density = parameters.starburst_density / (2.0F * M_PI_F);
    const float level = basis_sample(parameters.streaks, float4(density * cosine, density * sine, parameters.shimmer, 0.0F), field).value;
    return metal::pow(metal::max(0.0F, 2.0F * level - 1.0F), parameters.starburst_sharpness) * (1.0F - share) * (1.0F - share) * flare_color(table, 1U, share);
}

inline auto flare_bar(constant Flare_layer& parameters, const metal::texture2d<float, metal::access::read> table, const float2 offset, const float side) -> float3 {
    float cosine = 0.0F;
    const float sine = metal::sincos(parameters.bar_angle, cosine);
    const float share = metal::abs(offset.x * cosine - offset.y * sine) / parameters.bar_length;
    const float coverage = field_stroke(metal::abs(offset.x * sine + offset.y * cosine) * side, parameters.bar_thickness, 1.0F);
    return share < 1.0F && coverage > 0.0F ? (1.0F - share) * (1.0F - share) * coverage * flare_color(table, 2U, share) : float3(0.0F);
}

inline auto flare_ring(constant Flare_layer& parameters, const metal::texture2d<float, metal::access::read> table, const float2 point, const float2 at, const float side) -> float3 {
    const float delta = metal::distance(point, parameters.ring_magnification * at) - parameters.ring_radius;
    const float coverage = field_stroke(metal::abs(delta) * side, parameters.ring_width * side, parameters.ring_band);
    return coverage > 0.0F ? coverage * flare_color(table, 3U, metal::clamp(delta / parameters.ring_width + 0.5F, 0.0F, 1.0F)) : float3(0.0F);
}

inline auto flare_ghosts(constant Flare_layer& parameters, const metal::texture2d<float, metal::access::read> table, const float2 point, const float2 at, const float side) -> float3 {
    const uint draws = seeded(parameters.draws);
    float3 sum = float3(0.0F);
    for (int ghost = 0; ghost < parameters.ghost_count; ++ghost) {
        const float4 draw = uniforms(int4(ghost, 0, 0, 0), draws);
        const float place = (float(ghost) + 0.5F + parameters.ghost_variation * (draw.y - 0.5F)) / float(parameters.ghost_count);
        const float scale = metal::mix(parameters.ghost_first, parameters.ghost_last, place);
        const float shrink = 1.0F - parameters.ghost_variation * draw.x;
        const float radius = parameters.ghost_size * shrink;
        const float ramp = parameters.ghost_softness * radius + 1.0F;
        const float2 offset = (point - scale * at) * side;
        if (!(metal::length(offset) <= (parameters.iris.circumradius * radius + ramp / 2.0F) / metal::min(parameters.iris.squeeze, 1.0F))) {
            continue;
        }
        const float flip = metal::copysign(1.0F, scale);
        const float3 weights = iris_weights(parameters.iris, parameters.fringe, iris_outline(parameters.iris, float2(flip * offset.x, -flip * offset.y)), radius, ramp).rgb;
        if (metal::any(weights > 0.0F)) {
            sum += (1.0F / (shrink * shrink)) * flare_color(table, 4U, place) * weights;
        }
    }
    return sum;
}

inline auto flare_light(constant Flare_layer& parameters, const metal::texture2d<float, metal::access::read> table, const float2 point, const float2 at, const float side) -> float3 {
    const float2 offset = point - at;
    return (parameters.hotspot_gain > 0.0F ? parameters.hotspot_gain * flare_hotspot(parameters, table, offset, side) : float3(0.0F))
           + (parameters.starburst_gain > 0.0F ? parameters.starburst_gain * flare_starburst(parameters, table, offset, seeded(parameters.field)) : float3(0.0F))
           + (parameters.bar_gain > 0.0F ? parameters.bar_gain * flare_bar(parameters, table, offset, side) : float3(0.0F))
           + (parameters.ring_gain > 0.0F ? parameters.ring_gain * flare_ring(parameters, table, point, at, side) : float3(0.0F))
           + (parameters.ghost_gain > 0.0F ? parameters.ghost_gain * flare_ghosts(parameters, table, point, at, side) : float3(0.0F));
}

// --- [RAYS]

inline auto ray_marched(constant Ray_march& parameters, const metal::texture2d<float, metal::access::read> light, const float2 source, const uint2 position) -> float3 {
    const float2 point = float2(position) + 0.5F;
    const float distance = metal::max(1.0F, metal::distance(source, point));
    const float steps = metal::floor(metal::min(parameters.reach, distance));
    const float density = 1.0F - parameters.jitter;
    const float limit = density * steps;
    float3 sum = float3(0.0F);
    float total = 0.0F;
    if (limit > 0.0F) {
        const float offset = parameters.jitter == 0.0F ? 0.0F : uniforms(int4(int2(position), 0, 0), seeded(parameters.seed)).x;
        const float2 step = (source - point) / distance;
        const float2 extent = float2(light.get_width(), light.get_height());
        for (int index = 0; float(index) + offset < limit; ++index) {
            const float along = (float(index) + offset) / density;
            const float2 at = point + along * step;
            if (metal::any(at < 0.0F || at > extent)) {
                break;
            }
            const float fade = 1.0F - along / steps;
            const float fall = fade * fade;
            sum += fall * bilinear(light, at, rasm_metal_wrap_mode_code_black, rasm_metal_wrap_mode_code_black).rgb;
            total += fall;
        }
    }
    return total != 0.0F ? sum / total : texel(light, int2(position), rasm_metal_wrap_mode_code_black, rasm_metal_wrap_mode_code_black).rgb;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void flare_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                            metal::texture2d<float, metal::access::read> table [[texture(1)]],
                            metal::texture2d<float, metal::access::read> visibility [[texture(2)]],
                            constant Flare_layer& parameters [[buffer(0)]],
                            constant rasm_metal_grid_origin& origin [[buffer(1)]],
                            const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const Optional<Projected> source = anchor_point(parameters.anchor);
    const float4 seen = visibility.read(uint2(0U, 0U));
    const float visible = seen.a > 0.0F ? seen.r : 1.0F;
    float3 light = float3(0.0F);
    if (source.has_value && visible != 0.0F) {
        const float side = float(metal::min(output.get_width(), output.get_height()));
        const metal::float3x2 frame = transform(parameters.frame);
        light = visible * flare_light(parameters, table, frame * float3(float2(position), 1.0F), frame * float3(source.value.point - 0.5F, 1.0F), side);
    }
    output.write(float4(light, source.has_value ? 1.0F : 0.0F), position);
}

[[kernel]] void flare_occlusion(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                metal::texture2d<float, metal::access::read> depth [[texture(1)]],
                                constant Flare_occlusion& parameters [[buffer(0)]],
                                const uint2 position [[thread_position_in_grid]]) {
    const Optional<Projected> source = anchor_point(parameters.anchor);
    if (!source.has_value) {
        output.write(float4(0.0F), position);
        return;
    }
    const float2 center = source.value.point;
    const float2 size = float2(depth.get_width(), depth.get_height());
    const float2 nearest = metal::floor(center);
    const float2 pixel = metal::floor(center - parameters.radius) + float2(position);
    const bool reached = metal::distance(metal::clamp(nearest, 0.0F, size - 1.0F) + 0.5F, center) <= parameters.radius;
    const bool inside = metal::all(pixel >= 0.0F && pixel < size) && (reached ? metal::distance(pixel + 0.5F, center) <= parameters.radius : metal::all(pixel == nearest));
    output.write(inside ? float4(depth.read(uint2(pixel)).r < source.value.depth ? 0.0F : 1.0F, 0.0F, 0.0F, 1.0F) : float4(0.0F), position);
}

[[kernel]] void ray_occlusion(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                              metal::texture2d<float, metal::access::read> light [[texture(1)]],
                              metal::texture2d<float, metal::access::read> depth [[texture(2)]],
                              constant Ray_occlusion& parameters [[buffer(0)]],
                              const uint2 position [[thread_position_in_grid]]) {
    const Optional<Projected> source = anchor_point(parameters.anchor);
    output.write(source.has_value && anchor_hidden(depth, int2(position), source.value.depth) ? float4(0.0F) : light.read(position), position);
}

[[kernel]] void ray_march(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                          metal::texture2d<float, metal::access::read> light [[texture(1)]],
                          metal::texture2d<float, metal::access::read> tint [[texture(2)]],
                          constant Ray_march& parameters [[buffer(0)]],
                          constant rasm_metal_grid_origin& origin [[buffer(1)]],
                          const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const Optional<Projected> source = anchor_point(parameters.anchor);
    const float3 marched = source.has_value ? ray_marched(parameters, light, source.value.point, position) : float3(0.0F);
    output.write(float4(parameters.gain * tint.read(uint2(0U, 0U)).rgb * marched, source.has_value ? 1.0F : 0.0F), position);
}
