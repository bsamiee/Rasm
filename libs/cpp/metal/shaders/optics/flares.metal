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

inline auto anchor_point(const AnchorParameters anchor) -> Optional<Projected> {
    const Optional<Projected> source = anchor.Projected == 0U    ? Optional<Projected>{{float2(anchor.Position), INFINITY}, true}
                                       : anchor.Target.w != 0.0F ? camera_pixel(anchor.Camera, float4(anchor.Target).xyz)
                                                                 : distant(anchor.Camera, float4(anchor.Target).xyz);
    return {source.Value, source.HasValue && metal::all(metal::isfinite(source.Value.Point)) && !metal::isnan(source.Value.Depth)};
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

inline auto flare_hotspot(constant FlareLayer& parameters, const metal::texture2d<float, metal::access::read> table, const float2 offset, const float side) -> float3 {
    const float reach = metal::length(offset);
    const float coverage = metal::min(field_coverage((reach - parameters.HotspotSize) * side, parameters.HotspotBand), 2.0F * parameters.HotspotSize * side / parameters.HotspotBand);
    return coverage > 0.0F ? coverage * flare_color(table, 0U, metal::min(reach / parameters.HotspotSize, 1.0F)) : float3(0.0F);
}

inline auto flare_starburst(constant FlareLayer& parameters, const metal::texture2d<float, metal::access::read> table, const float2 offset, const uint field) -> float3 {
    const float share = metal::length(offset) / parameters.StarburstLength;
    if (!(share < 1.0F)) {
        return float3(0.0F);
    }
    float cosine = 0.0F;
    const float sine = metal::sincos(metal::atan2(offset.y, offset.x), cosine);
    const float density = parameters.StarburstDensity / (2.0F * M_PI_F);
    const float level = basis_sample(parameters.Streaks, float4(density * cosine, density * sine, parameters.Shimmer, 0.0F), field).Value;
    return metal::pow(metal::max(0.0F, 2.0F * level - 1.0F), parameters.StarburstSharpness) * (1.0F - share) * (1.0F - share) * flare_color(table, 1U, share);
}

inline auto flare_bar(constant FlareLayer& parameters, const metal::texture2d<float, metal::access::read> table, const float2 offset, const float side) -> float3 {
    float cosine = 0.0F;
    const float sine = metal::sincos(parameters.BarAngle, cosine);
    const float share = metal::abs(offset.x * cosine - offset.y * sine) / parameters.BarLength;
    const float coverage = field_stroke(metal::abs(offset.x * sine + offset.y * cosine) * side, parameters.BarThickness, 1.0F);
    return share < 1.0F && coverage > 0.0F ? (1.0F - share) * (1.0F - share) * coverage * flare_color(table, 2U, share) : float3(0.0F);
}

inline auto flare_ring(constant FlareLayer& parameters, const metal::texture2d<float, metal::access::read> table, const float2 point, const float2 at, const float side) -> float3 {
    const float delta = metal::distance(point, parameters.RingMagnification * at) - parameters.RingRadius;
    const float coverage = field_stroke(metal::abs(delta) * side, parameters.RingWidth * side, parameters.RingBand);
    return coverage > 0.0F ? coverage * flare_color(table, 3U, metal::clamp(delta / parameters.RingWidth + 0.5F, 0.0F, 1.0F)) : float3(0.0F);
}

inline auto flare_ghosts(constant FlareLayer& parameters, const metal::texture2d<float, metal::access::read> table, const float2 point, const float2 at, const float side) -> float3 {
    const uint draws = seeded(parameters.Draws);
    float3 sum = float3(0.0F);
    for (int ghost = 0; ghost < parameters.GhostCount; ++ghost) {
        const float4 draw = uniforms(int4(ghost, 0, 0, 0), draws);
        const float place = (float(ghost) + 0.5F + parameters.GhostVariation * (draw.y - 0.5F)) / float(parameters.GhostCount);
        const float scale = metal::mix(parameters.GhostFirst, parameters.GhostLast, place);
        const float shrink = 1.0F - parameters.GhostVariation * draw.x;
        const float radius = parameters.GhostSize * shrink;
        const float ramp = parameters.GhostSoftness * radius + 1.0F;
        const float2 offset = (point - scale * at) * side;
        if (!(metal::length(offset) <= (parameters.Iris.Circumradius * radius + ramp / 2.0F) / metal::min(parameters.Iris.Squeeze, 1.0F))) {
            continue;
        }
        const float flip = metal::copysign(1.0F, scale);
        const float3 weights = iris_weights(parameters.Iris, parameters.Fringe, iris_outline(parameters.Iris, float2(flip * offset.x, -flip * offset.y)), radius, ramp).rgb;
        if (metal::any(weights > 0.0F)) {
            sum += (1.0F / (shrink * shrink)) * flare_color(table, 4U, place) * weights;
        }
    }
    return sum;
}

inline auto flare_light(constant FlareLayer& parameters, const metal::texture2d<float, metal::access::read> table, const float2 point, const float2 at, const float side) -> float3 {
    const float2 offset = point - at;
    return (parameters.HotspotGain > 0.0F ? parameters.HotspotGain * flare_hotspot(parameters, table, offset, side) : float3(0.0F))
           + (parameters.StarburstGain > 0.0F ? parameters.StarburstGain * flare_starburst(parameters, table, offset, seeded(parameters.Field)) : float3(0.0F))
           + (parameters.BarGain > 0.0F ? parameters.BarGain * flare_bar(parameters, table, offset, side) : float3(0.0F))
           + (parameters.RingGain > 0.0F ? parameters.RingGain * flare_ring(parameters, table, point, at, side) : float3(0.0F))
           + (parameters.GhostGain > 0.0F ? parameters.GhostGain * flare_ghosts(parameters, table, point, at, side) : float3(0.0F));
}

// --- [RAYS]

inline auto ray_marched(constant RayMarch& parameters, const metal::texture2d<float, metal::access::read> light, const float2 source, const uint2 position) -> float3 {
    const float2 point = float2(position) + 0.5F;
    const float distance = metal::max(1.0F, metal::distance(source, point));
    const float steps = metal::floor(metal::min(parameters.Reach, distance));
    const float density = 1.0F - parameters.Jitter;
    const float limit = density * steps;
    float3 sum = float3(0.0F);
    float total = 0.0F;
    if (limit > 0.0F) {
        const float offset = parameters.Jitter == 0.0F ? 0.0F : uniforms(int4(int2(position), 0, 0), seeded(parameters.Seed)).x;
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
            sum += fall * bilinear(light, at, WrapModeCodeBlack, WrapModeCodeBlack).rgb;
            total += fall;
        }
    }
    return total != 0.0F ? sum / total : texel(light, int2(position), WrapModeCodeBlack, WrapModeCodeBlack).rgb;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void flare_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                            metal::texture2d<float, metal::access::read> table [[texture(1)]],
                            metal::texture2d<float, metal::access::read> visibility [[texture(2)]],
                            constant FlareLayer& parameters [[buffer(0)]],
                            constant GridOrigin& origin [[buffer(1)]],
                            const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const Optional<Projected> source = anchor_point(parameters.Anchor);
    const float4 seen = visibility.read(uint2(0U, 0U));
    const float visible = seen.a > 0.0F ? seen.r : 1.0F;
    float3 light = float3(0.0F);
    if (source.HasValue && visible != 0.0F) {
        const float side = float(metal::min(output.get_width(), output.get_height()));
        const metal::float3x2 frame = transform(parameters.Frame);
        light = visible * flare_light(parameters, table, frame * float3(float2(position), 1.0F), frame * float3(source.Value.Point - 0.5F, 1.0F), side);
    }
    output.write(float4(light, source.HasValue ? 1.0F : 0.0F), position);
}

[[kernel]] void flare_occlusion(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                metal::texture2d<float, metal::access::read> depth [[texture(1)]],
                                constant FlareOcclusion& parameters [[buffer(0)]],
                                const uint2 position [[thread_position_in_grid]]) {
    const Optional<Projected> source = anchor_point(parameters.Anchor);
    if (!source.HasValue) {
        output.write(float4(0.0F), position);
        return;
    }
    const float2 center = source.Value.Point;
    const float2 size = float2(depth.get_width(), depth.get_height());
    const float2 nearest = metal::floor(center);
    const float2 pixel = metal::floor(center - parameters.Radius) + float2(position);
    const bool reached = metal::distance(metal::clamp(nearest, 0.0F, size - 1.0F) + 0.5F, center) <= parameters.Radius;
    const bool inside = metal::all(pixel >= 0.0F && pixel < size) && (reached ? metal::distance(pixel + 0.5F, center) <= parameters.Radius : metal::all(pixel == nearest));
    output.write(inside ? float4(depth.read(uint2(pixel)).r < source.Value.Depth ? 0.0F : 1.0F, 0.0F, 0.0F, 1.0F) : float4(0.0F), position);
}

[[kernel]] void ray_occlusion(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                              metal::texture2d<float, metal::access::read> light [[texture(1)]],
                              metal::texture2d<float, metal::access::read> depth [[texture(2)]],
                              constant RayOcclusion& parameters [[buffer(0)]],
                              const uint2 position [[thread_position_in_grid]]) {
    const Optional<Projected> source = anchor_point(parameters.Anchor);
    output.write(source.HasValue && anchor_hidden(depth, int2(position), source.Value.Depth) ? float4(0.0F) : light.read(position), position);
}

[[kernel]] void ray_march(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                          metal::texture2d<float, metal::access::read> light [[texture(1)]],
                          metal::texture2d<float, metal::access::read> tint [[texture(2)]],
                          constant RayMarch& parameters [[buffer(0)]],
                          constant GridOrigin& origin [[buffer(1)]],
                          const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const Optional<Projected> source = anchor_point(parameters.Anchor);
    const float3 marched = source.HasValue ? ray_marched(parameters, light, source.Value.Point, position) : float3(0.0F);
    output.write(float4(parameters.Gain * tint.read(uint2(0U, 0U)).rgb * marched, source.HasValue ? 1.0F : 0.0F), position);
}
