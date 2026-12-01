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

inline auto anchor_point(const AnchorTerms anchor) -> Optional<Projected> {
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

inline auto flare_hotspot(constant FlareTerms& terms, const metal::texture2d<float, metal::access::read> table, const float2 offset, const float side) -> float3 {
    const float reach = metal::length(offset);
    return metal::min(field_coverage((reach - terms.HotspotSize) * side, terms.HotspotBand), 2.0f * terms.HotspotSize * side / terms.HotspotBand)
           * flare_color(table, 0u, metal::min(reach / terms.HotspotSize, 1.0f));
}

inline auto flare_starburst(constant FlareTerms& terms, const metal::texture2d<float, metal::access::read> table, const float2 offset, const uint field) -> float3 {
    const float share = metal::min(metal::length(offset) / terms.StarburstLength, 1.0f);
    const float angle = metal::atan2(offset.y, offset.x);
    const float density = terms.StarburstDensity / (2.0f * M_PI_F);
    const float level = share < 1.0f ? basis_sample(terms.Streaks, float4(density * metal::cos(angle), density * metal::sin(angle), terms.Shimmer, 0.0f), field).Value : 0.0f;
    return (share < 1.0f ? metal::pow(metal::max(0.0f, 2.0f * level - 1.0f), terms.StarburstSharpness) * (1.0f - share) * (1.0f - share) : 0.0f) * flare_color(table, 1u, share);
}

inline auto flare_bar(constant FlareTerms& terms, const metal::texture2d<float, metal::access::read> table, const float2 offset, const float side) -> float3 {
    float cosine = 0.0f;
    const float sine = metal::sincos(terms.BarAngle, cosine);
    const float share = metal::min(metal::abs(offset.x * cosine - offset.y * sine) / terms.BarLength, 1.0f);
    return (1.0f - share) * (1.0f - share) * field_stroke(metal::abs(offset.x * sine + offset.y * cosine) * side, terms.BarThickness, 1.0f) * flare_color(table, 2u, share);
}

inline auto flare_ring(constant FlareTerms& terms, const metal::texture2d<float, metal::access::read> table, const float2 point, const float2 at, const float side) -> float3 {
    const float delta = metal::distance(point, terms.RingMagnification * at) - terms.RingRadius;
    return field_stroke(metal::abs(delta) * side, terms.RingWidth * side, terms.RingBand) * flare_color(table, 3u, metal::clamp(delta / terms.RingWidth + 0.5f, 0.0f, 1.0f));
}

inline auto flare_ghosts(constant FlareTerms& terms, const metal::texture2d<float, metal::access::read> table, const float2 point, const float2 at, const float side) -> float3 {
    const uint draws = seeded(terms.Draws);
    const uint count = table.get_width() / 5u;
    float3 sum = float3(0.0f);
    for (int ghost = 0; ghost < terms.GhostCount; ++ghost) {
        const float4 draw = uniforms(int4(ghost, 0, 0, 0), draws);
        const float place = (float(ghost) + 0.5f + terms.GhostVariation * (draw.y - 0.5f)) / float(terms.GhostCount);
        const float scale = metal::mix(terms.GhostFirst, terms.GhostLast, place);
        const float shrink = 1.0f - terms.GhostVariation * draw.x;
        const float radius = terms.GhostSize * shrink;
        const float ramp = terms.GhostSoftness * radius + 1.0f;
        const float2 offset = (point - scale * at) * side;
        const float flip = metal::copysign(1.0f, scale);
        const float4 color = ramp_sample(table, 4u * count, count, 0.0f, place);
        sum += metal::length(offset) <= (terms.Iris.Circumradius * radius + ramp / 2.0f) / metal::min(terms.Iris.Squeeze, 1.0f)
                   ? color.rgb * (color.a / (shrink * shrink)) * iris_weights(terms.Iris, terms.Fringe, iris_outline(terms.Iris, float2(flip * offset.x, -flip * offset.y)), radius, ramp).rgb
                   : float3(0.0f);
    }
    return sum;
}

inline auto flare_light(constant FlareTerms& terms, const metal::texture2d<float, metal::access::read> table, const float2 point, const float2 at, const float side) -> float3 {
    return (terms.HotspotGain > 0.0f ? terms.HotspotGain * flare_hotspot(terms, table, point - at, side) : float3(0.0f))
           + (terms.StarburstGain > 0.0f ? terms.StarburstGain * flare_starburst(terms, table, point - at, seeded(terms.Field)) : float3(0.0f))
           + (terms.BarGain > 0.0f ? terms.BarGain * flare_bar(terms, table, point - at, side) : float3(0.0f))
           + (terms.RingGain > 0.0f ? terms.RingGain * flare_ring(terms, table, point, at, side) : float3(0.0f))
           + (terms.GhostGain > 0.0f ? terms.GhostGain * flare_ghosts(terms, table, point, at, side) : float3(0.0f));
}

// --- [RAYS]

inline auto ray_light(const metal::texture2d<float, metal::access::read> light, const float2 point) -> float4 { return bilinear(light, point, WrapModeCodeBlack, WrapModeCodeBlack); }

inline auto ray_marched(constant RayMarch& terms, const metal::texture2d<float, metal::access::read> light, const float2 source, const float2 point, const float offset) -> float4 {
    const float distance = metal::max(1.0f, metal::distance(source, point));
    const float steps = metal::floor(metal::min(terms.Reach, distance));
    const float2 step = (source - point) / distance;
    const float2 extent = float2(light.get_width(), light.get_height());
    float4 sum = float4(0.0f);
    float total = 0.0f;
    for (int index = 0; float(index) <= (1.0f - terms.Jitter) * steps; ++index) {
        const float along = terms.Jitter == 1.0f ? 0.0f : (float(index) + offset) / (1.0f - terms.Jitter);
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

[[kernel]] void flare_terms(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                            metal::texture2d<float, metal::access::read> table [[texture(1)]],
                            metal::texture2d<float, metal::access::read> visibility [[texture(2)]],
                            constant FlareTerms& terms [[buffer(0)]],
                            constant GridOrigin& origin [[buffer(1)]],
                            const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const Optional<Projected> source = anchor_point(terms.Anchor);
    const float side = float(metal::min(output.get_width(), output.get_height()));
    const metal::float3x2 frame = transform(terms.Frame);
    const float4 seen = visibility.read(uint2(0u, 0u));
    output.write(source.HasValue
                     ? float4((seen.a > 0.0f ? seen.r : 1.0f) * flare_light(terms, table, frame * float3(float2(position), 1.0f), frame * float3(source.Value.Point - 0.5f, 1.0f), side), 1.0f)
                     : float4(0.0f),
                 position);
}

[[kernel]] void flare_occlusion(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                metal::texture2d<float, metal::access::read> depth [[texture(1)]],
                                constant FlareOcclusion& terms [[buffer(0)]],
                                const uint2 position [[thread_position_in_grid]]) {
    const Optional<Projected> source = anchor_point(terms.Anchor);
    const float2 size = float2(depth.get_width(), depth.get_height());
    const int2 pixel = int2(metal::floor(source.Value.Point - terms.Radius)) + int2(position);
    const bool reached = metal::distance(metal::clamp(metal::floor(source.Value.Point), 0.0f, size - 1.0f) + 0.5f, source.Value.Point) <= terms.Radius;
    const bool inside = metal::all(pixel >= 0 && float2(pixel) < size)
                        && (reached ? metal::distance(float2(pixel) + 0.5f, source.Value.Point) <= terms.Radius : metal::all(pixel == int2(metal::floor(source.Value.Point))));
    output.write(source.HasValue && inside ? float4(anchor_hidden(depth, pixel, source.Value.Depth) ? 0.0f : 1.0f, 0.0f, 0.0f, 1.0f) : float4(0.0f), position);
}

[[kernel]] void ray_occlusion(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                              metal::texture2d<float, metal::access::read> light [[texture(1)]],
                              metal::texture2d<float, metal::access::read> depth [[texture(2)]],
                              constant RayOcclusion& terms [[buffer(0)]],
                              const uint2 position [[thread_position_in_grid]]) {
    const Optional<Projected> source = anchor_point(terms.Anchor);
    output.write(source.HasValue && anchor_hidden(depth, int2(position), source.Value.Depth) ? float4(0.0f) : light.read(position), position);
}

[[kernel]] void ray_march(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                          metal::texture2d<float, metal::access::read> light [[texture(1)]],
                          metal::texture2d<float, metal::access::read> tint [[texture(2)]],
                          constant RayMarch& terms [[buffer(0)]],
                          constant GridOrigin& origin [[buffer(1)]],
                          const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const Optional<Projected> source = anchor_point(terms.Anchor);
    const float2 point = float2(position) + 0.5f;
    const float offset = terms.Jitter == 0.0f ? 0.0f : uniforms(int4(int2(position), 0, 0), seeded(terms.Seed)).x;
    const float4 marched = !source.HasValue ? float4(0.0f) : terms.Reach == 0.0f ? ray_light(light, point) : ray_marched(terms, light, source.Value.Point, point, offset);
    output.write(float4(terms.Gain * tint.read(uint2(0u, 0u)).rgb * marched.rgb, source.HasValue ? 1.0f : 0.0f), position);
}
