#include <Fields.h>
#include <Grading.h>
#include <Hash.h>
#include <Iris.h>
#include <Noise.h>
#include <Projections.h>
#include <Sampling.h>
#include <ShaderTypes.h>

#include "Flares.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ANCHORS]

inline auto anchor_point(const AnchorParameters anchor) -> Optional<Projected> {
    return anchor.Projected == 0u    ? Optional<Projected>{{float2(anchor.Position), INFINITY}, true}
           : anchor.Target.w != 0.0f ? camera_pixel(anchor.Camera, float4(anchor.Target).xyz)
                                     : distant(anchor.Camera, float4(anchor.Target).xyz);
}

inline auto anchor_hidden(const metal::texture2d<float, metal::access::read> depth, const int2 pixel, const float source) -> bool {
    return metal::all(pixel >= 0 && pixel < int2(depth.get_width(), depth.get_height())) && depth.read(uint2(pixel)).r < source;
}

// --- [ELEMENTS]

inline auto flare_color(const metal::texture2d<float, metal::access::read> table, const uint element, const float tone) -> float3 {
    const uint count = table.get_width() / 5u;
    const float4 color = ramp_sample(table, element * count, count, 0.0f, tone);
    return color.rgb * color.a;
}

inline auto flare_hotspot(constant FlareLayer& parameters, const metal::texture2d<float, metal::access::read> table, const float2 offset, const float side) -> float3 {
    const float reach = metal::length(offset);
    return metal::min(field_coverage((reach - parameters.HotspotSize) * side, parameters.HotspotBand), 2.0f * parameters.HotspotSize * side / parameters.HotspotBand)
           * flare_color(table, 0u, metal::min(reach / parameters.HotspotSize, 1.0f));
}

inline auto flare_starburst(constant FlareLayer& parameters, const metal::texture2d<float, metal::access::read> table, const float2 offset, const uint field) -> float3 {
    const float share = metal::min(metal::length(offset) / parameters.StarburstLength, 1.0f);
    const float angle = metal::atan2(offset.y, offset.x);
    const float density = parameters.StarburstDensity / (2.0f * M_PI_F);
    const float level = share < 1.0f ? basis_sample(parameters.Streaks, float4(density * metal::cos(angle), density * metal::sin(angle), parameters.Shimmer, 0.0f), field).Value : 0.0f;
    return (share < 1.0f ? metal::pow(metal::max(0.0f, 2.0f * level - 1.0f), parameters.StarburstSharpness) * (1.0f - share) * (1.0f - share) : 0.0f) * flare_color(table, 1u, share);
}

inline auto flare_bar(constant FlareLayer& parameters, const metal::texture2d<float, metal::access::read> table, const float2 offset, const float side) -> float3 {
    float cosine = 0.0f;
    const float sine = metal::sincos(parameters.BarAngle, cosine);
    const float share = metal::min(metal::abs(offset.x * cosine - offset.y * sine) / parameters.BarLength, 1.0f);
    return (1.0f - share) * (1.0f - share) * field_stroke(metal::abs(offset.x * sine + offset.y * cosine) * side, parameters.BarThickness, 1.0f) * flare_color(table, 2u, share);
}

inline auto flare_ring(constant FlareLayer& parameters, const metal::texture2d<float, metal::access::read> table, const float2 point, const float2 at, const float side) -> float3 {
    const float delta = metal::distance(point, parameters.RingMagnification * at) - parameters.RingRadius;
    return field_stroke(metal::abs(delta) * side, parameters.RingWidth * side, parameters.RingBand) * flare_color(table, 3u, metal::clamp(delta / parameters.RingWidth + 0.5f, 0.0f, 1.0f));
}

inline auto flare_ghosts(constant FlareLayer& parameters, const metal::texture2d<float, metal::access::read> table, const float2 point, const float2 at, const float side) -> float3 {
    const uint draws = seeded(parameters.Draws);
    const uint count = table.get_width() / 5u;
    float3 sum = float3(0.0f);
    for (int ghost = 0; ghost < parameters.GhostCount; ++ghost) {
        const float4 draw = uniforms(int4(ghost, 0, 0, 0), draws);
        const float place = (float(ghost) + 0.5f + parameters.GhostVariation * (draw.y - 0.5f)) / float(parameters.GhostCount);
        const float scale = metal::mix(parameters.GhostFirst, parameters.GhostLast, place);
        const float shrink = 1.0f - parameters.GhostVariation * draw.x;
        const float radius = parameters.GhostSize * shrink;
        const float ramp = parameters.GhostSoftness * radius + 1.0f;
        const float2 offset = (point - scale * at) * side;
        const float flip = metal::copysign(1.0f, scale);
        const float4 color = ramp_sample(table, 4u * count, count, 0.0f, place);
        sum += metal::length(offset) <= (parameters.Iris.Circumradius * radius + ramp / 2.0f) / metal::min(parameters.Iris.Squeeze, 1.0f)
                   ? color.rgb * (color.a / (shrink * shrink))
                         * iris_weights(parameters.Iris, parameters.Fringe, iris_outline(parameters.Iris, float2(flip * offset.x, -flip * offset.y)), radius, ramp).rgb
                   : float3(0.0f);
    }
    return sum;
}

inline auto flare_light(constant FlareLayer& parameters, const metal::texture2d<float, metal::access::read> table, const float2 point, const float2 at, const float side) -> float3 {
    return (parameters.HotspotGain > 0.0f ? parameters.HotspotGain * flare_hotspot(parameters, table, point - at, side) : float3(0.0f))
           + (parameters.StarburstGain > 0.0f ? parameters.StarburstGain * flare_starburst(parameters, table, point - at, seeded(parameters.Field)) : float3(0.0f))
           + (parameters.BarGain > 0.0f ? parameters.BarGain * flare_bar(parameters, table, point - at, side) : float3(0.0f))
           + (parameters.RingGain > 0.0f ? parameters.RingGain * flare_ring(parameters, table, point, at, side) : float3(0.0f))
           + (parameters.GhostGain > 0.0f ? parameters.GhostGain * flare_ghosts(parameters, table, point, at, side) : float3(0.0f));
}

// --- [RAYS]

inline auto ray_light(const metal::texture2d<float, metal::access::read> light, const float2 point) -> float4 { return bilinear(light, point, WrapModeCodeBlack, WrapModeCodeBlack); }

inline auto ray_marched(constant RayMarch& parameters, const metal::texture2d<float, metal::access::read> light, const float2 source, const float2 point, const float offset) -> float4 {
    const float distance = metal::max(1.0f, metal::distance(source, point));
    const float steps = metal::floor(metal::min(parameters.Reach, distance));
    const float2 step = (source - point) / distance;
    const float2 extent = float2(light.get_width(), light.get_height());
    float4 sum = float4(0.0f);
    float total = 0.0f;
    for (int index = 0; float(index) <= (1.0f - parameters.Jitter) * steps; ++index) {
        const float along = parameters.Jitter == 1.0f ? 0.0f : (float(index) + offset) / (1.0f - parameters.Jitter);
        const float2 at = point + along * step;
        if (metal::any(at < 0.0f || at > extent)) {
            break;
        }
        const float fall = (1.0f - along / steps) * (1.0f - along / steps);
        sum += fall * ray_light(light, at);
        total += fall;
    }
    return total != 0.0f ? sum / total : ray_light(light, point);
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
    const float side = float(metal::min(output.get_width(), output.get_height()));
    const metal::float3x2 frame = transform(parameters.Frame);
    const float4 seen = visibility.read(uint2(0u, 0u));
    output.write(source.HasValue
                     ? float4((seen.a > 0.0f ? seen.r : 1.0f) * flare_light(parameters, table, frame * float3(float2(position), 1.0f), frame * float3(source.Value.Point - 0.5f, 1.0f), side), 1.0f)
                     : float4(0.0f),
                 position);
}

[[kernel]] void flare_occlusion(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                metal::texture2d<float, metal::access::read> depth [[texture(1)]],
                                constant FlareOcclusion& parameters [[buffer(0)]],
                                const uint2 position [[thread_position_in_grid]]) {
    const Optional<Projected> source = anchor_point(parameters.Anchor);
    const float2 size = float2(depth.get_width(), depth.get_height());
    const int2 pixel = int2(metal::floor(source.Value.Point - parameters.Radius)) + int2(position);
    const bool reached = metal::distance(metal::clamp(metal::floor(source.Value.Point), 0.0f, size - 1.0f) + 0.5f, source.Value.Point) <= parameters.Radius;
    const bool inside = metal::all(pixel >= 0 && float2(pixel) < size)
                        && (reached ? metal::distance(float2(pixel) + 0.5f, source.Value.Point) <= parameters.Radius : metal::all(pixel == int2(metal::floor(source.Value.Point))));
    output.write(source.HasValue && inside ? float4(anchor_hidden(depth, pixel, source.Value.Depth) ? 0.0f : 1.0f, 0.0f, 0.0f, 1.0f) : float4(0.0f), position);
}

[[kernel]] void ray_occlusion(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                              metal::texture2d<float, metal::access::read> light [[texture(1)]],
                              metal::texture2d<float, metal::access::read> depth [[texture(2)]],
                              constant RayOcclusion& parameters [[buffer(0)]],
                              const uint2 position [[thread_position_in_grid]]) {
    const Optional<Projected> source = anchor_point(parameters.Anchor);
    output.write(source.HasValue && anchor_hidden(depth, int2(position), source.Value.Depth) ? float4(0.0f) : light.read(position), position);
}

[[kernel]] void ray_march(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                          metal::texture2d<float, metal::access::read> light [[texture(1)]],
                          metal::texture2d<float, metal::access::read> tint [[texture(2)]],
                          constant RayMarch& parameters [[buffer(0)]],
                          constant GridOrigin& origin [[buffer(1)]],
                          const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const Optional<Projected> source = anchor_point(parameters.Anchor);
    const float2 point = float2(position) + 0.5f;
    const float offset = parameters.Jitter == 0.0f ? 0.0f : uniforms(int4(int2(position), 0, 0), seeded(parameters.Seed)).x;
    const float4 marched = !source.HasValue ? float4(0.0f) : parameters.Reach == 0.0f ? ray_light(light, point) : ray_marched(parameters, light, source.Value.Point, point, offset);
    output.write(float4(parameters.Gain * tint.read(uint2(0u, 0u)).rgb * marched.rgb, source.HasValue ? 1.0f : 0.0f), position);
}
