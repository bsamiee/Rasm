#include <metal_stdlib>

#include "metal/shaders/optics/filtering.h"
#include "metal/shaders/shared/iris.h"
#include "metal/shaders/shared/projections.h"
#include "metal/shaders/shared/sampling.h"
#include "metal/shaders/shared/shader_types.h"

// --- [TYPES] ---------------------------------------------------------------------------

using Read = metal::texture2d<float, metal::access::read>;
using Sampled = metal::texture2d<float, metal::access::sample>;
using Write = metal::texture2d<float, metal::access::write>;

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace {

constant float pyramid[5] = {1.0F / 16.0F, 4.0F / 16.0F, 6.0F / 16.0F, 4.0F / 16.0F, 1.0F / 16.0F};
constant float3 ghost_tints[4] = {float3(0.0F), float3(0.0F, 1.0F, 1.0F), float3(1.0F, 1.0F, 0.0F), float3(1.0F, 0.0F, 1.0F)};
constant int2 neighbors[4] = {int2(1, 0), int2(-1, 0), int2(0, 1), int2(0, -1)};
constexpr metal::sampler linear_clamp(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_edge);
constexpr metal::sampler linear_zero(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_zero);

}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto extent_of(const Read texture) -> int2 { return int2(uint2(texture.get_width(), texture.get_height())); }

inline auto clamped(const Read texture, const int2 point) -> float4 { return texel(texture, point, WrapModeCodeClamp, WrapModeCodeClamp); }

inline auto upsampled(const Read coarse, const uint2 position) -> float4 {
    const int2 size = extent_of(coarse);
    const int2 base = int2(position) >> 1;
    const int2 odd = int2(position) & 1;
    float4 sum = float4(0.0F);
    for (int down = odd.y - 1; down <= 1; ++down) {
        for (int across = odd.x - 1; across <= 1; ++across) {
            const int2 offset = int2(across, down);
            const int2 folded = metal::min(metal::abs(base + offset), size - 1);
            const float2 weights = metal::select(metal::select(float2(1.0F), float2(6.0F), offset == int2(0)), float2(4.0F), odd == int2(1));
            sum += weights.x * weights.y * coarse.read(uint2(folded));
        }
    }
    return sum / 64.0F;
}

inline auto ghost_copy(const Sampled source, const float2 middle, const float2 offset, const float reach, const float scale) -> float4 {
    const float weight = 1.0F - metal::abs(scale) * reach;
    return weight > 0.0F ? weight * source.sample(linear_zero, middle + scale * offset) : float4(0.0F);
}

inline auto lattice(const metal::texture2d_array<float, metal::access::sample> slabs, const int slice, const float2 point) -> float2 {
    const float4 held = slabs.sample(linear_clamp, point, uint(slice / 2));
    return slice % 2 == 0 ? held.xy : held.zw;
}

template <typename Edge>
inline auto marked(const Read depth, const Read prior, const uint first, const uint2 position, const Edge edge) -> float4 {
    const int2 size = extent_of(depth);
    const float own = depth.read(position).r;
    float4 held = first != 0 ? float4(0.0F, 0.0F, INFINITY, 0.0F) : prior.read(position);
    for (uint side = 0; side < 4; ++side) {
        const int2 partner = int2(position) + neighbors[side];
        if (metal::any(partner < int2(0)) || metal::any(partner >= size) || !edge(int2(position), partner, side)) {
            continue;
        }
        const float other = depth.read(uint2(partner)).r;
        held = float4(own < other ? 1.0F : held.x, own >= other ? 1.0F : held.y, metal::min(held.z, metal::min(own, other)), 0.0F);
    }
    return held;
}

inline auto sinc(const float x) -> float { return x == 0.0F ? 1.0F : metal::sinpi(x) / (M_PI_F * x); }

inline auto energy(const Read spectrum, const int grid, const float2 point) -> float {
    const float2 base = metal::floor(point);
    const float2 share = point - base;
    const int2 remainder = int2(metal::fmod(base, float2(grid)));
    const int2 first = metal::select(remainder, remainder + grid, remainder < 0);
    const int2 last = metal::select(first + 1, int2(0), first == grid - 1);
    float4 taps;
    for (int tap = 0; tap < 4; ++tap) {
        const int2 at = metal::select(first, last, bool2((tap & 1) != 0, tap >= 2));
        const int2 reflected = metal::select(at, grid - at, at != 0);
        taps[tap] = spectrum.read(uint2(at.x <= grid / 2 ? at : reflected)).r;
    }
    const float2 rows = metal::mix(taps.xz, taps.yw, share.x);
    return metal::mix(rows.x, rows.y, share.y);
}

inline auto diffracted(const Read spectrum, const int grid, const float scale, const float2 offset) -> float {
    if (metal::all(offset == 0.0F)) {
        return spectrum.read(uint2(uint(grid / 2))).r;
    }
    const float2 point = float(grid / 2) + scale * offset;
    if (!metal::all(metal::isfinite(point))) {
        return 0.0F;
    }
    const float2 window = (scale / float(grid)) * offset;
    const float amplitude = sinc(window.x) * sinc(window.y);
    return energy(spectrum, grid, point) * (amplitude * amplitude);
}

inline auto spencer(const float degrees) -> float {
    return 0.384F * 2.61e6F * metal::exp(-metal::pow(degrees / 0.02F, 2.0F)) + 0.478F * 20.91F / metal::pow(degrees + 0.02F, 3.0F) + 0.138F * 72.37F / metal::pow(degrees + 0.02F, 2.0F);
}

inline auto outline_distances(const int2 point, const float4 seeds) -> int2 {
    const int4 offset = point.xyxy - int4(seeds);
    const int4 squared = offset * offset;
    return metal::select(int2(INT_MAX), squared.xz + squared.yw, seeds.xz >= 0.0F);
}

inline auto contour_width(const constant OutlinesParameters& parameters, const Read taper, const float depth) -> float {
    float width = parameters.Pixels;
    if (parameters.HasWorld != 0) {
        const ProjectionParameters lens = parameters.Camera.Lens;
        const bool orthographic = lens.Kind == ProjectionCodeOrthographic;
        const float distance = orthographic ? 1.0F : metal::abs(depth);
        if (metal::isinf(distance)) {
            return 0.0F;
        }
        const float2 center = extent_of(lens) * 0.5F;
        const float unit = orthographic ? 0.0F : 1.0F;
        const float3 across = projection_point(lens, center + float2(1.0F, 0.0F), unit) - projection_point(lens, center, unit);
        width = metal::min((parameters.Meters / distance) / metal::precise::length(across), width);
    }
    if (parameters.HasTaper == 0) {
        return width;
    }
    const float stop = metal::clamp(parameters.Near / depth, 0.0F, 1.0F) * float(taper.get_width() - 1);
    const float4 scale = metal::mix(taper.read(uint2(uint(stop), 0)), taper.read(uint2(metal::min(uint(stop) + 1, taper.get_width() - 1), 0)), metal::fract(stop));
    return width * metal::max3(scale.r, scale.g, scale.b);
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void bloom_downsample(Write output [[texture(0)]], Read finer [[texture(1)]], constant BloomDownsample& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    float4 sum = float4(0.0F);
    for (int down = -2; down <= 2; ++down) {
        for (int across = -2; across <= 2; ++across) {
            const float4 color = clamped(finer, 2 * int2(position) + int2(across, down));
            const float4 tap = parameters.Weighted != 0 ? (1.0F / (1.0F + metal::max(0.0F, metal::max3(color.r, color.g, color.b)))) * float4(color.rgb, 1.0F) : color;
            sum += pyramid[across + 2] * pyramid[down + 2] * tap;
        }
    }
    output.write(parameters.Weighted == 0 ? sum : sum.a > 0.0F ? float4(sum.rgb / sum.a, 0.0F) : float4(0.0F), position);
}

[[kernel]] void
bloom_merge(Write output [[texture(0)]], Read fine [[texture(1)]], Read coarse [[texture(2)]], constant BloomMerge& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    output.write(parameters.Fine * fine.read(position) + parameters.Coarse * upsampled(coarse, position), position);
}

[[kernel]] void ghost_sources(Write output [[texture(0)]], Sampled narrow [[texture(1)]], Sampled wide [[texture(2)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 middle = float2(output.get_width(), output.get_height()) / 2.0F;
    const float2 offset = float2(position) + 0.5F - middle;
    const float reach = metal::length(offset / middle);
    output.write(ghost_copy(narrow, middle, offset, reach, 2.13F) + ghost_copy(wide, middle, offset, reach, -0.97F), position);
}

[[kernel]] void ghost_copies(Write output [[texture(0)]], Sampled prior [[texture(1)]], constant GhostCopies& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 middle = float2(output.get_width(), output.get_height()) / 2.0F;
    const float2 offset = float2(position) + 0.5F - middle;
    const float reach = metal::length(offset / middle);
    float4 sum = prior.read(position);
    for (uint copy = 0; copy < 4; ++copy) {
        const float remaining = float(parameters.Iterations - parameters.Pass) - (float(copy) + (parameters.Iterations % 2 == 1 ? 0.5F : 0.0F)) / 4.0F;
        const float spread = 2.1F * remaining / float(parameters.Iterations);
        const float3 tint = (1.0F - ghost_tints[copy] * parameters.Modulation) / 4.0F;
        const float3 color = ghost_copy(prior, middle, offset, reach, copy % 2 == 1 ? -0.99F / spread : spread).rgb;
        sum.rgb += metal::select(float3(0.0F), tint * color, tint != 0.0F);
    }
    output.write(sum, position);
}

[[kernel]] void bokeh_magnitude(Write output [[texture(0)]], Read radius [[texture(1)]], const uint2 position [[thread_position_in_grid]]) {
    output.write(float4(metal::abs(radius.read(position).r)), position);
}

[[kernel]] void bokeh_radii(Write output [[texture(0)]], Read radius [[texture(1)]], Read blurred [[texture(2)]], const uint2 position [[thread_position_in_grid]]) {
    const float signed_radius = radius.read(position).r;
    output.write(float4(metal::copysign(metal::min(metal::abs(signed_radius), blurred.read(position).r), signed_radius)), position);
}

[[kernel]] void bokeh_gather(Write output [[texture(0)]],
                             Read source [[texture(1)]],
                             Read radii [[texture(2)]],
                             Read extremes [[texture(3)]],
                             constant BokehGatherParameters& parameters [[buffer(0)]],
                             constant GridOrigin& origin [[buffer(1)]],
                             const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const float own = metal::abs(radii.read(position).r);
    const float near = metal::max(0.0F, -extremes.read(uint2(0, 0)).r);
    const int2 reach = int2(metal::ceil(metal::min(metal::max(own, near), parameters.Cap) * parameters.Iris.Circumradius * float2(1.0F / parameters.Iris.Squeeze, 1.0F)));
    float4 sum = float4(0.0F);
    float4 total = float4(0.0F);
    for (int down = -reach.y; down <= reach.y; ++down) {
        for (int across = -reach.x; across <= reach.x; ++across) {
            const int2 at = int2(position) + int2(across, down);
            const float4 weights = iris_tap(parameters.Iris, parameters.Fringe, iris_outline(parameters.Iris, -float2(across, down)), metal::abs(metal::min(clamped(radii, at).r, own)));
            if (metal::any(weights > 0.0F)) {
                sum += metal::select(float4(0.0F), weights * clamped(source, at), weights > 0.0F);
            }
            total += weights;
        }
    }
    output.write(sum / total, position);
}

[[kernel]] void tone_stops(Write output [[texture(0)]],
                           Read source [[texture(1)]],
                           Read levels [[texture(2)]],
                           Read range [[texture(3)]],
                           constant ToneStops& parameters [[buffer(0)]],
                           const uint2 position [[thread_position_in_grid]]) {
    const float level = levels.read(position).r;
    const float stop = metal::clamp((level - range.read(uint2(0, 0)).r) / parameters.Spacing, 0.0F, float(parameters.Slices - 2));
    output.write(float4(level, metal::max(source.read(position).a, 0.0F), stop, 0.0F), position);
}

[[kernel]] void local_tone(Write output [[texture(0)]],
                           Read source [[texture(1)]],
                           Read stops [[texture(2)]],
                           metal::texture2d_array<float, metal::access::sample> slabs [[texture(3)]],
                           Sampled cells [[texture(4)]],
                           constant LocalToneParameters& parameters [[buffer(0)]],
                           const uint2 position [[thread_position_in_grid]]) {
    const float4 color = source.read(position);
    if (!(color.a > 0.0F)) {
        output.write(color, position);
        return;
    }
    const float4 placed = stops.read(position);
    const int slice = int(metal::floor(placed.z));
    const float2 at = (float2(position) + 0.5F) / float(parameters.Pitch);
    const float2 graded = metal::mix(lattice(slabs, slice, at), lattice(slabs, slice + 1, at), placed.z - float(slice));
    const float2 smooth = cells.sample(linear_clamp, at).xy;
    const float2 local = graded.y > 0.0F ? graded : smooth;
    const float gray = metal::log2(parameters.MiddleGray);
    const float level = metal::mix(local.x / local.y, smooth.x / smooth.y, 0.6F) - gray;
    const float gain = metal::exp2(gray + level * (level > 0.0F ? parameters.Highlights : parameters.Shadows) + (placed.x - gray - level) * parameters.Detail - placed.x);
    output.write(float4(color.rgb * gain, color.a), position);
}

[[kernel]] void kuwahara_quadrants(Write output [[texture(0)]],
                                   Read means [[texture(1)]],
                                   Read squares [[texture(2)]],
                                   constant KuwaharaQuadrantsParameters& parameters [[buffer(0)]],
                                   const uint2 position [[thread_position_in_grid]]) {
    float4 chosen = float4(0.0F);
    float best = INFINITY;
    for (uint quadrant = 0; quadrant < 4; ++quadrant) {
        const uint2 at = position + uint2(int2((quadrant & 1) != 0 ? parameters.Reach : 0, quadrant < 2 ? parameters.Reach : 0));
        const float4 mean = means.read(at);
        const float3 spread = (squares.read(at) - mean * mean).rgb;
        const float sum = spread.r + spread.g + spread.b;
        chosen = quadrant == 0 || sum < best ? mean : chosen;
        best = quadrant == 0 ? sum : metal::min(sum, best);
    }
    output.write(chosen, position);
}

[[kernel]] void structure_tensor(Write output [[texture(0)]], Read horizontal [[texture(1)]], Read vertical [[texture(2)]], const uint2 position [[thread_position_in_grid]]) {
    const float3 across = horizontal.read(position).rgb;
    const float3 down = vertical.read(position).rgb;
    output.write(float4(metal::dot(across, across), metal::dot(across, down), metal::dot(down, down), 0.0F), position);
}

[[kernel]] void kuwahara_sectors(Write output [[texture(0)]],
                                 Read source [[texture(1)]],
                                 Read structure [[texture(2)]],
                                 constant KuwaharaSectorsParameters& parameters [[buffer(0)]],
                                 constant GridOrigin& origin [[buffer(1)]],
                                 const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const float4 pixel = source.read(position);
    if (parameters.Radius == 0.0F) {
        output.write(pixel, position);
        return;
    }
    const float overlap = 2.0F / parameters.Radius;
    metal::array<float4, 8> sums;
    metal::array<float4, 8> squares;
    const float envelope = (overlap + metal::cospi(1.5F / float(sums.size()))) / metal::pow(metal::sinpi(1.5F / float(sums.size())), 2.0F);
    const float4 tensor = structure.read(position);
    const float mean = (tensor.x + tensor.z) / 2.0F;
    const float root = metal::length(float2(tensor.x - tensor.z, 2.0F * tensor.y)) / 2.0F;
    const float angle = metal::atan2(-2.0F * tensor.y, tensor.z - tensor.x) / 2.0F;
    float cosine = 0.0F;
    const float sine = metal::sincos(angle, cosine);
    const float2 axis = float2(cosine, sine);
    const float stretch = 1.0F + parameters.Eccentricity * (mean > 0.0F ? root / mean : 0.0F);
    const float2 scale = float2(parameters.Radius * stretch, parameters.Radius / stretch);
    const int2 reach = int2(metal::ceil(float2(metal::length(scale * axis), metal::length(scale * axis.yx))));
    const float4 center = float4(pixel.rgb, 1.0F);
    for (uint sector = 0; sector < sums.size(); ++sector) {
        sums[sector] = center / float(sums.size());
        squares[sector] = center * center / float(sums.size());
    }
    for (int down = 0; down <= reach.y; ++down) {
        for (int across = down == 0 ? 1 : -reach.x; across <= reach.x; ++across) {
            const float2 disk = float2(axis.x * float(across) + axis.y * float(down), axis.x * float(down) - axis.y * float(across)) / scale;
            const float distance = metal::dot(disk, disk);
            if (distance > 1.0F) {
                continue;
            }
            const float4 projections = float4(disk.x, (disk.x - disk.y) / M_SQRT2_F, disk.y, (disk.x + disk.y) / M_SQRT2_F);
            const float4 bend = overlap - envelope * projections * projections;
            const float4 swing = float4(projections.z, projections.w, -projections.x, -projections.y);
            const float4 low = metal::max(bend + swing, 0.0F);
            const float4 high = metal::max(bend - swing, 0.0F);
            const float radial = metal::exp(-M_PI_F * distance) / metal::dot(low * low + high * high, float4(1.0F));
            const float4 lower = low * low * radial;
            const float4 higher = high * high * radial;
            const float4 upper = float4(clamped(source, int2(position) + int2(across, down)).rgb, 1.0F);
            const float4 opposite = float4(clamped(source, int2(position) - int2(across, down)).rgb, 1.0F);
            for (uint sector = 0; sector < sums.size() / 2; ++sector) {
                sums[sector] += lower[sector] * upper + higher[sector] * opposite;
                squares[sector] += lower[sector] * upper * upper + higher[sector] * opposite * opposite;
                sums[sector + sums.size() / 2] += higher[sector] * upper + lower[sector] * opposite;
                squares[sector + sums.size() / 2] += higher[sector] * upper * upper + lower[sector] * opposite * opposite;
            }
        }
    }
    metal::array<float, 8> deviations;
    float least = INFINITY;
    for (uint sector = 0; sector < sums.size(); ++sector) {
        const float share = sums[sector].w;
        sums[sector] /= share;
        const float3 spread = metal::sqrt(metal::max((squares[sector] / share - sums[sector] * sums[sector]).rgb, 0.0F));
        deviations[sector] = metal::max(0.02F, spread.r + spread.g + spread.b);
        least = metal::min(least, deviations[sector]);
    }
    float4 total = float4(0.0F);
    float weight = 0.0F;
    for (uint sector = 0; sector < sums.size(); ++sector) {
        const float focus = metal::pow(least / deviations[sector], 16.0F * parameters.Sharpness * parameters.Sharpness);
        total += sums[sector] * focus;
        weight += focus;
    }
    output.write(float4(total.rgb / weight, pixel.a), position);
}

[[kernel]] void
edge_fold(Write output [[texture(0)]], Read response [[texture(1)]], Read total [[texture(2)]], constant EdgeFold& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float4 each = response.read(position);
    const float4 held = parameters.First != 0 ? float4(0.0F) : total.read(position);
    output.write(parameters.Strongest != 0 ? metal::max(held, each) : held + each * each, position);
}

[[kernel]] void edge_response(Write output [[texture(0)]], Read total [[texture(1)]], constant EdgeResponseParameters& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float3 folded = total.read(position).rgb;
    output.write(float4((parameters.Strongest != 0 ? folded : metal::sqrt(folded)) * parameters.Gain, 1.0F), position);
}

[[kernel]] void edge_seeds(Write output [[texture(0)]], Read source [[texture(1)]], constant EdgeSeeds& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float3 edges = source.read(position).rgb;
    output.write(float4(metal::max3(edges.r, edges.g, edges.b) > parameters.Threshold ? 1.0F : 0.0F), position);
}

[[kernel]] void lines(Write output [[texture(0)]],
                      Read distances [[texture(1)]],
                      Read line [[texture(2)]],
                      Read under [[texture(3)]],
                      constant LinesParameters& parameters [[buffer(0)]],
                      const uint2 position [[thread_position_in_grid]]) {
    const float coverage = metal::clamp(parameters.Width / 2.0F - distances.read(position).r, 0.0F, 1.0F);
    const float alpha = metal::max(coverage, parameters.Floor);
    output.write(float4(metal::mix(under.read(uint2(0, 0)).rgb, line.read(uint2(0, 0)).rgb, coverage) * alpha, alpha), position);
}

[[kernel]] void outline_disparity(Write output [[texture(0)]], Read guide [[texture(1)]], constant OutlineDisparity& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float depth = guide.read(position).r;
    output.write(float4(parameters.Orthographic != 0 ? (metal::isinf(depth) ? 0.0F : depth) : 1.0F / depth), position);
}

[[kernel]] void outlines_identity(Write output [[texture(0)]],
                                  Read guide [[texture(1)]],
                                  Read depth [[texture(2)]],
                                  Read prior [[texture(3)]],
                                  constant OutlinesIdentityParameters& parameters [[buffer(0)]],
                                  const uint2 position [[thread_position_in_grid]]) {
    output.write(marked(depth, prior, parameters.First, position, [=](const int2 own, const int2 partner, const uint) { return guide.read(uint2(own)).r != guide.read(uint2(partner)).r; }), position);
}

[[kernel]] void outlines_crease(Write output [[texture(0)]],
                                Read guide [[texture(1)]],
                                Read depth [[texture(2)]],
                                Read prior [[texture(3)]],
                                constant OutlinesCreaseParameters& parameters [[buffer(0)]],
                                const uint2 position [[thread_position_in_grid]]) {
    output.write(marked(depth,
                        prior,
                        parameters.First,
                        position,
                        [=](const int2 own, const int2 partner, const uint) {
                            const float3 first = guide.read(uint2(own)).rgb;
                            const float3 second = guide.read(uint2(partner)).rgb;
                            return metal::dot(first, second) < parameters.Cosine * metal::sqrt(metal::dot(first, first) * metal::dot(second, second));
                        }),
                 position);
}

[[kernel]] void outlines_silhouette(Write output [[texture(0)]],
                                    Read disparity [[texture(1)]],
                                    Read depth [[texture(2)]],
                                    Read prior [[texture(3)]],
                                    Read across [[texture(4)]],
                                    Read down [[texture(5)]],
                                    constant OutlinesSilhouetteParameters& parameters [[buffer(0)]],
                                    const uint2 position [[thread_position_in_grid]]) {
    const auto bent = [=](const int2 at, const uint side) {
        const float curvature = (side < 2 ? across : down).read(uint2(at)).r;
        const float level = disparity.read(uint2(at)).r;
        return curvature * curvature > parameters.StepSquared * level * level;
    };
    output.write(marked(depth, prior, parameters.First, position, [=](const int2 own, const int2 partner, const uint side) { return bent(own, side) && bent(partner, side); }), position);
}

[[kernel]] void
outline_claim(Write output [[texture(0)]], Read marks [[texture(1)]], Read claims [[texture(2)]], constant OutlineClaim& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float4 mark = marks.read(position);
    const float claimed = parameters.First != 0 ? 0.0F : claims.read(position).w;
    output.write(float4(claimed == 0.0F ? mark.x : 0.0F, claimed == 0.0F ? mark.y : 0.0F, mark.z, metal::max(claimed, metal::max(mark.x, mark.y))), position);
}

[[kernel]] void outline_seeds(Write output [[texture(0)]], Read claims [[texture(1)]], const uint2 position [[thread_position_in_grid]]) {
    const float4 claim = claims.read(position);
    const float2 seed = float2(position);
    output.write(float4(claim.x > 0.0F ? seed : float2(-1.0F), claim.y > 0.0F ? seed : float2(-1.0F)), position);
}

[[kernel]] void jump_flood(Write output [[texture(0)]], Read labels [[texture(1)]], constant JumpFlood& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const int2 own = int2(position);
    const int2 size = extent_of(labels);
    float4 best = labels.read(position);
    int2 distance = outline_distances(own, best);
    for (int down = -1; down <= 1; ++down) {
        for (int across = -1; across <= 1; ++across) {
            const int2 at = own + parameters.Step * int2(across, down);
            if ((across == 0 && down == 0) || metal::any(at < int2(0) || at >= size)) {
                continue;
            }
            const float4 candidate = labels.read(uint2(at));
            const int2 separation = outline_distances(own, candidate);
            const bool2 closer = separation < distance;
            best = metal::select(best, candidate, closer.xxyy);
            distance = metal::select(distance, separation, closer);
        }
    }
    output.write(best, position);
}

[[kernel]] void outlines(Write output [[texture(0)]],
                         Read labels [[texture(1)]],
                         Read claims [[texture(2)]],
                         Read light [[texture(3)]],
                         Read taper [[texture(4)]],
                         Read layer [[texture(5)]],
                         constant OutlinesParameters& parameters [[buffer(0)]],
                         const uint2 position [[thread_position_in_grid]]) {
    const float4 seeds = labels.read(position);
    const int2 distances = outline_distances(int2(position), seeds);
    const bool inner = distances.x <= distances.y;
    const float2 seed = inner ? seeds.xy : seeds.zw;
    const int squared = inner ? distances.x : distances.y;
    const float alignment = inner ? -parameters.Alignment : parameters.Alignment;
    const float cover = seed.x >= 0.0F ? contour_width(parameters, taper, claims.read(uint2(seed)).z) * (1.0F + alignment) / 2.0F - metal::sqrt(float(squared)) : 0.0F;
    const float4 held = parameters.First != 0 ? float4(0.0F) : layer.read(position);
    output.write(held + (1.0F - held.a) * metal::clamp(cover, 0.0F, 1.0F) * float4(light.read(uint2(0, 0)).rgb, 1.0F), position);
}

[[kernel]] void spread_veiling(Write output [[texture(0)]], constant SpreadVeilingParameters& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const int2 at = int2(position) + int2(parameters.Block.Left, parameters.Block.Top);
    const int2 size = int2(parameters.Block.Width, parameters.Block.Height);
    output.write(metal::all(at < size) ? float4(spencer(parameters.DegreesPerPixel * metal::length(float2(at - (size - 1) / 2)))) : float4(0.0F), position);
}

[[kernel]] void spread_bokeh(Write output [[texture(0)]], constant SpreadBokehParameters& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 outline = iris_outline(parameters.Iris, float2(int2(position) - int2(uint2(output.get_width(), output.get_height())) / 2));
    const float4 radii = float4(parameters.Radii);
    output.write(float4(iris_tap(parameters.Iris, parameters.Fringe, outline, radii.r).r,
                        iris_tap(parameters.Iris, parameters.Fringe, outline, radii.g).g,
                        iris_tap(parameters.Iris, parameters.Fringe, outline, radii.b).b,
                        iris_tap(parameters.Iris, parameters.Fringe, outline, radii.a).a),
                 position);
}

[[kernel]] void diffraction_iris(Write output [[texture(0)]], const device DiffractionIrisParameters& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 corner = float2(int2(position) - parameters.Side / 2);
    const float sign = (position.x + position.y) % 2 == 0 ? 1.0F : -1.0F;
    output.write(float4(sign * iris_mass(parameters.Iris, float(parameters.Side) / (2.0F * parameters.Iris.Circumradius), 0.0F, float4(corner, corner + 1.0F), parameters.Rule)), position);
}

[[kernel]] void diffraction_lines(Write output [[texture(0)]],
                                  Read spectrum [[texture(1)]],
                                  const device DiffractionLines& parameters [[buffer(0)]],
                                  constant GridOrigin& origin [[buffer(1)]],
                                  const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const int grid = int(spectrum.get_height());
    const int2 center = (int2(parameters.Block.Width, parameters.Block.Height) - 1) / 2;
    const float wavelength = parameters.Matching.read(uint2(position.x, 0)).w;
    const float scale = 550.0F * 1.22F * parameters.Circumradius / parameters.Airy / wavelength;
    float sum = 0.0F;
    for (int down = int(position.y); down < parameters.Block.Height; down += int(output.get_height())) {
        for (int across = 0; across < parameters.Block.Width; ++across) {
            sum += diffracted(spectrum, grid, scale, float2(int2(across, down) - center));
        }
    }
    output.write(float4(sum), position);
}

[[kernel]] void diffraction(Write output [[texture(0)]],
                            Read spectrum [[texture(1)]],
                            Read sums [[texture(2)]],
                            const device DiffractionLines& parameters [[buffer(0)]],
                            constant GridOrigin& origin [[buffer(1)]],
                            const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const int2 at = int2(position) + int2(parameters.Block.Left, parameters.Block.Top);
    const int2 size = int2(parameters.Block.Width, parameters.Block.Height);
    if (metal::any(at >= size)) {
        output.write(float4(0.0F), position);
        return;
    }
    const int grid = int(spectrum.get_height());
    const int2 center = (size - 1) / 2;
    const float2 offset = float2(at - center);
    const float spread = 550.0F * 1.22F * parameters.Circumradius / parameters.Airy;
    float3 sum = float3(0.0F);
    for (uint row = 0; row < parameters.Matching.get_width(); ++row) {
        const float normalization = sums.read(uint2(row, 0)).r;
        if (normalization > 0.0F) {
            const float4 matching = parameters.Matching.read(uint2(row, 0));
            sum += matching.rgb * diffracted(spectrum, grid, spread / matching.w, offset) / normalization;
        }
    }
    output.write(float4(sum, metal::all(at == center) ? 1.0F : 0.0F), position);
}

[[kernel]] void spectral_gain(Write output [[texture(0)]], constant SpectralGain& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 frequency =
        float2(float(position.x), position.y <= uint(parameters.Height / 2) ? float(position.y) : float(int(position.y) - parameters.Height)) / float2(parameters.Width, parameters.Height);
    const float knee = 1.0F / parameters.Scale;
    const float reference = metal::pow(1.0F / float(metal::max(parameters.Width, parameters.Height)), 2.0F) + knee * knee;
    const float gain = metal::all(position == uint2(0)) ? 0.0F : metal::pow((metal::dot(frequency, frequency) + knee * knee) / reference, -parameters.Exponent / 4.0F);
    output.write(float4(gain, parameters.Coverage, 0.0F, 0.0F), position);
}

[[kernel]] void exposure_half(Write output [[texture(0)]], Read source [[texture(1)]], const uint2 position [[thread_position_in_grid]]) { output.write(float4(source.read(uint2(0, 0)).r), position); }
