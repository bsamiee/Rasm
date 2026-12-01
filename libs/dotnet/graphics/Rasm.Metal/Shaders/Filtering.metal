#include <Filtering.h>
#include <Iris.h>
#include <Projections.h>
#include <ShaderTypes.h>

#include <metal_stdlib>

// --- [TYPES] ---------------------------------------------------------------------------

using Read = metal::texture2d<float, metal::access::read>;
using Write = metal::texture2d<float, metal::access::write>;

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace {

constant float pyramid[5] = {1.0f / 16.0f, 4.0f / 16.0f, 6.0f / 16.0f, 4.0f / 16.0f, 1.0f / 16.0f};
constant float3 ghost_tints[4] = {float3(0.0f), float3(0.0f, 1.0f, 1.0f), float3(1.0f, 1.0f, 0.0f), float3(1.0f, 0.0f, 1.0f)};
constant int2 neighbors[4] = {int2(1, 0), int2(-1, 0), int2(0, 1), int2(0, -1)};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto extent_of(const Read texture) -> int2 { return int2(texture.get_width(), texture.get_height()); }

inline auto clamped(const Read texture, const int2 point) -> float4 { return texture.read(uint2(metal::clamp(point, int2(0), extent_of(texture) - 1))); }

inline auto bordered(const Read texture, const int2 point) -> float4 { return metal::all(point >= int2(0)) && metal::all(point < extent_of(texture)) ? texture.read(uint2(point)) : float4(0.0f); }

inline auto bilinear(const Read texture, const float2 point) -> float4 {
    const float2 base = metal::floor(point);
    const float2 share = point - base;
    const int2 at = int2(base);
    return metal::mix(
        metal::mix(bordered(texture, at), bordered(texture, at + int2(1, 0)), share.x), metal::mix(bordered(texture, at + int2(0, 1)), bordered(texture, at + int2(1, 1)), share.x), share.y);
}

inline auto centered(const Read texture, const float2 point) -> float4 {
    const float2 folded = metal::clamp(point, float2(0.5f), float2(extent_of(texture)) - 0.5f) - 0.5f;
    const float2 base = metal::floor(folded);
    const float2 share = folded - base;
    const int2 at = int2(base);
    return metal::mix(metal::mix(clamped(texture, at), clamped(texture, at + int2(1, 0)), share.x), metal::mix(clamped(texture, at + int2(0, 1)), clamped(texture, at + int2(1, 1)), share.x), share.y);
}

inline auto upsampled(const Read coarse, const uint2 position) -> float4 {
    const int2 size = extent_of(coarse);
    const int2 base = int2(position) >> 1;
    const int2 odd = int2(position) & 1;
    float4 sum = float4(0.0f);
    for (int down = -1; down <= 1; ++down) {
        for (int across = -1; across <= 1; ++across) {
            const int2 offset = int2(across, down);
            const int2 tap = base + offset;
            const int2 folded = metal::select(metal::min(tap, size - 1), metal::min(-tap, size - 1), tap < int2(0));
            const float2 weights = metal::select(metal::select(float2(1.0f), float2(6.0f), offset == int2(0)), metal::select(float2(0.0f), float2(4.0f), offset >= int2(0)), odd == int2(1));
            sum += weights.x * weights.y * coarse.read(uint2(folded));
        }
    }
    return sum / 64.0f;
}

inline auto ghost_reach(const float2 point, const float2 middle) -> float { return metal::length((point + 0.5f - middle) / middle); }

inline auto ghost_copy(const Read source, const float2 point, const float2 middle, const float scale) -> float4 {
    return metal::max(1.0f - metal::abs(scale) * ghost_reach(point, middle), 0.0f) * bilinear(source, middle - 0.5f + scale * (point - middle + 0.5f));
}

inline auto lattice(const metal::texture2d_array<float, metal::access::read> slabs, const int slice, const float2 point) -> float2 {
    const float2 folded = metal::clamp(point, float2(0.5f), float2(slabs.get_width(), slabs.get_height()) - 0.5f) - 0.5f;
    const float2 base = metal::floor(folded);
    const float2 share = folded - base;
    const int2 limit = int2(slabs.get_width(), slabs.get_height()) - 1;
    const auto texel = [=](const int2 offset) -> float2 {
        const float4 held = slabs.read(uint2(metal::min(int2(base) + offset, limit)), uint(slice / 2));
        return slice % 2 == 0 ? held.xy : held.zw;
    };
    return metal::mix(metal::mix(texel(int2(0, 0)), texel(int2(1, 0)), share.x), metal::mix(texel(int2(0, 1)), texel(int2(1, 1)), share.x), share.y);
}

template <typename Edge>
inline auto marked(const Read depth, const Read prior, const uint first, const uint2 position, const Edge edge) -> float4 {
    const int2 size = extent_of(depth);
    const float own = depth.read(position).r;
    float4 held = first != 0 ? float4(0.0f, 0.0f, INFINITY, 0.0f) : prior.read(position);
    for (uint side = 0; side < 4; ++side) {
        const int2 partner = int2(position) + neighbors[side];
        if (metal::any(partner < int2(0)) || metal::any(partner >= size) || !edge(int2(position), partner, side)) {
            continue;
        }
        const float other = depth.read(uint2(partner)).r;
        held = float4(own < other ? 1.0f : held.x, own >= other ? 1.0f : held.y, metal::min(held.z, metal::min(own, other)), 0.0f);
    }
    return held;
}

inline auto sinc(const float x) -> float { return x == 0.0f ? 1.0f : metal::sinpi(x) / (M_PI_F * x); }

inline auto energy(const Read spectrum, const int grid, const float2 point) -> float {
    const float2 base = metal::floor(point);
    const float2 share = point - base;
    const auto texel = [=](const int2 offset) -> float {
        const int2 at = ((int2(base) + offset) % grid + grid) % grid;
        return at.x <= grid / 2 ? spectrum.read(uint2(at)).r : spectrum.read(uint2(grid - at.x, (grid - at.y) % grid)).r;
    };
    return metal::mix(metal::mix(texel(int2(0, 0)), texel(int2(1, 0)), share.x), metal::mix(texel(int2(0, 1)), texel(int2(1, 1)), share.x), share.y);
}

inline auto diffracted(const Read spectrum, const device DiffractionLines& terms, const uint row, const int2 point) -> float {
    const float wavelength = terms.Matching.read(uint2(row, 0)).w;
    const float scale = 550.0f * 1.22f * terms.Circumradius / terms.Airy / wavelength;
    const float2 offset = float2(point - (int2(terms.Block.Width, terms.Block.Height) - 1) / 2);
    const float2 window = float2(sinc(scale / float(terms.Grid) * offset.x), sinc(scale / float(terms.Grid) * offset.y));
    return energy(spectrum, terms.Grid, float(terms.Grid / 2) + scale * offset) * metal::pow(window.x * window.y, 2.0f);
}

inline auto spencer(const float degrees) -> float {
    return 0.384f * 2.61e6f * metal::exp(-metal::pow(degrees / 0.02f, 2.0f)) + 0.478f * 20.91f / metal::pow(degrees + 0.02f, 3.0f) + 0.138f * 72.37f / metal::pow(degrees + 0.02f, 2.0f);
}

inline auto contour_width(const constant OutlinesTerms& terms, const Read taper, const float depth) -> float {
    const float2 center = float2(terms.Camera.Lens.Width, terms.Camera.Lens.Height) * 0.5f;
    const float3 here = projection_point(terms.Camera.Lens, center, 0.0f);
    const float3 next = projection_point(terms.Camera.Lens, center + float2(1.0f, 0.0f), 0.0f);
    const float3 direction = projection_point(terms.Camera.Lens, center + float2(1.0f, 0.0f), 1.0f) - next - (projection_point(terms.Camera.Lens, center, 1.0f) - here);
    const float world = terms.HasWorld != 0 ? metal::min(terms.Meters / metal::length(next - here + depth * direction), terms.Pixels) : terms.Pixels;
    const float stop = metal::clamp(terms.Near / depth, 0.0f, 1.0f) * float(taper.get_width() - 1);
    const float4 scale = metal::mix(taper.read(uint2(uint(stop), 0)), taper.read(uint2(metal::min(uint(stop) + 1, taper.get_width() - 1), 0)), metal::fract(stop));
    return terms.HasTaper != 0 ? world * metal::max(scale.r, metal::max(scale.g, scale.b)) : world;
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void bloom_downsample(Write output [[texture(0)]], Read finer [[texture(1)]], constant BloomDownsample& terms [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    float4 sum = float4(0.0f);
    for (int down = -2; down <= 2; ++down) {
        for (int across = -2; across <= 2; ++across) {
            const float4 color = clamped(finer, 2 * int2(position) + int2(across, down));
            const float weight = 1.0f / (1.0f + metal::max(0.0f, metal::max(color.r, metal::max(color.g, color.b))));
            sum += pyramid[across + 2] * pyramid[down + 2] * (terms.Weighted != 0 ? float4(color.rgb, 1.0f) * weight : color);
        }
    }
    output.write(terms.Weighted == 0 ? sum : sum.a > 0.0f ? float4(sum.rgb / sum.a, 0.0f) : float4(0.0f), position);
}

[[kernel]] void
bloom_merge(Write output [[texture(0)]], Read fine [[texture(1)]], Read coarse [[texture(2)]], constant BloomMerge& terms [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    output.write(terms.Fine * fine.read(position) + terms.Coarse * upsampled(coarse, position), position);
}

[[kernel]] void ghost_sources(Write output [[texture(0)]], Read narrow [[texture(1)]], Read wide [[texture(2)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 middle = float2(output.get_width(), output.get_height()) / 2.0f;
    output.write(ghost_copy(narrow, float2(position), middle, 2.13f) + ghost_copy(wide, float2(position), middle, -0.97f), position);
}

[[kernel]] void ghost_copies(Write output [[texture(0)]], Read prior [[texture(1)]], constant GhostCopies& terms [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 middle = float2(output.get_width(), output.get_height()) / 2.0f;
    float4 sum = prior.read(position);
    for (uint copy = 0; copy < 4; ++copy) {
        const float spread = 2.1f * (1.0f - (float(4 * terms.Pass) + float(copy) + (terms.Iterations % 2 == 1 ? 0.5f : 0.0f)) / float(4 * terms.Iterations));
        sum += float4((1.0f - ghost_tints[copy] * terms.Modulation) / 4.0f, 0.0f) * ghost_copy(prior, float2(position), middle, copy % 2 == 1 ? -0.99f / spread : spread);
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
                             constant BokehGatherTerms& terms [[buffer(0)]],
                             constant GridOrigin& origin [[buffer(1)]],
                             const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const float own = metal::abs(radii.read(position).r);
    const float near = metal::max(0.0f, -extremes.read(uint2(0, 0)).r);
    const int2 reach = int2(metal::ceil(metal::min(metal::max(own, near), terms.Cap) * terms.Iris.Circumradius * float2(1.0f / terms.Iris.Squeeze, 1.0f)));
    float4 sum = float4(0.0f);
    float4 total = float4(0.0f);
    for (int down = -reach.y; down <= reach.y; ++down) {
        for (int across = -reach.x; across <= reach.x; ++across) {
            const int2 at = int2(position) + int2(across, down);
            const float4 weights = iris_tap(terms.Iris, terms.Fringe, iris_outline(terms.Iris, -float2(across, down)), metal::abs(metal::min(clamped(radii, at).r, own)));
            sum += weights * clamped(source, at);
            total += weights;
        }
    }
    output.write(sum / total, position);
}

[[kernel]] void tone_stops(Write output [[texture(0)]],
                           Read source [[texture(1)]],
                           Read levels [[texture(2)]],
                           Read range [[texture(3)]],
                           constant ToneStops& terms [[buffer(0)]],
                           const uint2 position [[thread_position_in_grid]]) {
    const float level = levels.read(position).r;
    const float stop = metal::clamp((level - range.read(uint2(0, 0)).r) / terms.Spacing, 0.0f, float(terms.Slices - 2));
    output.write(float4(level, metal::max(source.read(position).a, 0.0f), stop, 0.0f), position);
}

[[kernel]] void local_tone(Write output [[texture(0)]],
                           Read source [[texture(1)]],
                           Read stops [[texture(2)]],
                           metal::texture2d_array<float, metal::access::read> slabs [[texture(3)]],
                           Read cells [[texture(4)]],
                           constant LocalToneTerms& terms [[buffer(0)]],
                           const uint2 position [[thread_position_in_grid]]) {
    const float4 color = source.read(position);
    const float4 placed = stops.read(position);
    const int slice = int(metal::floor(placed.z));
    const float2 at = (float2(position) + 0.5f) / float(terms.Pitch);
    const float2 graded = metal::mix(lattice(slabs, slice, at), lattice(slabs, slice + 1, at), placed.z - float(slice));
    const float2 smooth = centered(cells, at).xy;
    const float2 local = graded.y > 0.0f ? graded : smooth;
    const float gray = metal::log2(terms.MiddleGray);
    const float level = metal::mix(local.x / local.y, smooth.x / smooth.y, 0.6f) - gray;
    const float gain = metal::exp2(gray + level * (level > 0.0f ? terms.Highlights : terms.Shadows) + (placed.x - gray - level) * terms.Detail - placed.x);
    output.write(color.a > 0.0f ? float4(color.rgb * gain, color.a) : color, position);
}

[[kernel]] void kuwahara_quadrants(
    Write output [[texture(0)]], Read means [[texture(1)]], Read squares [[texture(2)]], constant KuwaharaQuadrantsTerms& terms [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    float4 chosen = float4(0.0f);
    float best = INFINITY;
    for (uint quadrant = 0; quadrant < 4; ++quadrant) {
        const uint2 at = position + uint2((quadrant & 1) != 0 ? terms.Reach : 0, quadrant < 2 ? terms.Reach : 0);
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
    output.write(float4(metal::dot(across, across), metal::dot(across, down), metal::dot(down, down), 0.0f), position);
}

[[kernel]] void kuwahara_sectors(Write output [[texture(0)]],
                                 Read source [[texture(1)]],
                                 Read structure [[texture(2)]],
                                 constant KuwaharaSectorsTerms& terms [[buffer(0)]],
                                 constant GridOrigin& origin [[buffer(1)]],
                                 const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const float overlap = 2.0f / terms.Radius;
    metal::array<float4, 8> sums;
    metal::array<float4, 8> squares;
    const float envelope = (overlap + metal::cospi(1.5f / float(sums.size()))) / metal::pow(metal::sinpi(1.5f / float(sums.size())), 2.0f);
    const float4 tensor = structure.read(position);
    const float mean = (tensor.x + tensor.z) / 2.0f;
    const float root = metal::length(float2(tensor.x - tensor.z, 2.0f * tensor.y)) / 2.0f;
    const float angle = metal::atan2(-2.0f * tensor.y, tensor.z - tensor.x) / 2.0f;
    const float2 axis = float2(metal::cos(angle), metal::sin(angle));
    const float stretch = 1.0f + terms.Eccentricity * (mean > 0.0f ? root / mean : 0.0f);
    const float2 scale = float2(terms.Radius * stretch, terms.Radius / stretch);
    const int2 reach = int2(metal::ceil(float2(metal::length(scale * axis), metal::length(scale * axis.yx))));
    const float4 center = float4(source.read(position).rgb, 1.0f);
    for (uint sector = 0; sector < sums.size(); ++sector) {
        sums[sector] = center / float(sums.size());
        squares[sector] = center * center / float(sums.size());
    }
    for (int down = 0; down <= reach.y; ++down) {
        for (int across = down == 0 ? 1 : -reach.x; across <= reach.x; ++across) {
            const float2 disk = float2(axis.x * float(across) + axis.y * float(down), axis.x * float(down) - axis.y * float(across)) / scale;
            const float distance = metal::dot(disk, disk);
            if (distance > 1.0f) {
                continue;
            }
            const float4 projections = float4(disk.x, (disk.x - disk.y) / M_SQRT2_F, disk.y, (disk.x + disk.y) / M_SQRT2_F);
            const float4 bend = overlap - envelope * projections * projections;
            const float4 swing = float4(projections.z, projections.w, -projections.x, -projections.y);
            const float4 low = metal::max(bend + swing, 0.0f);
            const float4 high = metal::max(bend - swing, 0.0f);
            const float radial = metal::exp(-M_PI_F * distance) / metal::dot(low * low + high * high, float4(1.0f));
            const float4 lower = low * low * radial;
            const float4 higher = high * high * radial;
            const float4 upper = float4(clamped(source, int2(position) + int2(across, down)).rgb, 1.0f);
            const float4 opposite = float4(clamped(source, int2(position) - int2(across, down)).rgb, 1.0f);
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
        const float4 mean = sums[sector] / sums[sector].w;
        const float3 spread = metal::sqrt(metal::max((squares[sector] / sums[sector].w - mean * mean).rgb, 0.0f));
        sums[sector] = mean;
        deviations[sector] = metal::max(0.02f, spread.r + spread.g + spread.b);
        least = metal::min(least, deviations[sector]);
    }
    float4 total = float4(0.0f);
    float weight = 0.0f;
    for (uint sector = 0; sector < sums.size(); ++sector) {
        const float focus = metal::pow(least / deviations[sector], 16.0f * terms.Sharpness * terms.Sharpness);
        total += sums[sector] * focus;
        weight += focus;
    }
    output.write(float4(total.rgb / weight, source.read(position).a), position);
}

[[kernel]] void
edge_fold(Write output [[texture(0)]], Read response [[texture(1)]], Read total [[texture(2)]], constant EdgeFold& terms [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float4 each = response.read(position);
    const float4 held = terms.First != 0 ? float4(0.0f) : total.read(position);
    output.write(terms.Strongest != 0 ? metal::max(held, each) : held + each * each, position);
}

[[kernel]] void edge_response(Write output [[texture(0)]], Read total [[texture(1)]], constant EdgeResponseTerms& terms [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float3 folded = total.read(position).rgb;
    output.write(float4((terms.Strongest != 0 ? folded : metal::sqrt(folded)) * terms.Gain, 1.0f), position);
}

[[kernel]] void edge_seeds(Write output [[texture(0)]], Read source [[texture(1)]], constant EdgeSeeds& terms [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float3 edges = source.read(position).rgb;
    output.write(float4(metal::max(edges.r, metal::max(edges.g, edges.b)) > terms.Threshold ? 1.0f : 0.0f), position);
}

[[kernel]] void lines(Write output [[texture(0)]],
                      Read distances [[texture(1)]],
                      Read line [[texture(2)]],
                      Read under [[texture(3)]],
                      constant LinesTerms& terms [[buffer(0)]],
                      const uint2 position [[thread_position_in_grid]]) {
    const float coverage = metal::clamp(terms.Width / 2.0f - distances.read(position).r, 0.0f, 1.0f);
    const float alpha = metal::max(coverage, terms.Floor);
    output.write(float4(metal::mix(under.read(uint2(0, 0)).rgb, line.read(uint2(0, 0)).rgb, coverage) * alpha, alpha), position);
}

[[kernel]] void outline_disparity(Write output [[texture(0)]], Read guide [[texture(1)]], constant OutlineDisparity& terms [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float depth = guide.read(position).r;
    output.write(float4(terms.Orthographic != 0 ? (metal::isinf(depth) ? 0.0f : depth) : 1.0f / depth), position);
}

[[kernel]] void outlines_identity(Write output [[texture(0)]],
                                  Read guide [[texture(1)]],
                                  Read depth [[texture(2)]],
                                  Read prior [[texture(3)]],
                                  constant OutlinesIdentityTerms& terms [[buffer(0)]],
                                  const uint2 position [[thread_position_in_grid]]) {
    output.write(marked(depth, prior, terms.First, position, [=](const int2 own, const int2 partner, const uint) { return guide.read(uint2(own)).r != guide.read(uint2(partner)).r; }), position);
}

[[kernel]] void outlines_crease(Write output [[texture(0)]],
                                Read guide [[texture(1)]],
                                Read depth [[texture(2)]],
                                Read prior [[texture(3)]],
                                constant OutlinesCreaseTerms& terms [[buffer(0)]],
                                const uint2 position [[thread_position_in_grid]]) {
    output.write(marked(depth,
                        prior,
                        terms.First,
                        position,
                        [=](const int2 own, const int2 partner, const uint) {
                            const float3 first = guide.read(uint2(own)).rgb;
                            const float3 second = guide.read(uint2(partner)).rgb;
                            return metal::dot(first, second) < terms.Cosine * metal::sqrt(metal::dot(first, first) * metal::dot(second, second));
                        }),
                 position);
}

[[kernel]] void outlines_silhouette(Write output [[texture(0)]],
                                    Read disparity [[texture(1)]],
                                    Read depth [[texture(2)]],
                                    Read prior [[texture(3)]],
                                    Read across [[texture(4)]],
                                    Read down [[texture(5)]],
                                    constant OutlinesSilhouetteTerms& terms [[buffer(0)]],
                                    const uint2 position [[thread_position_in_grid]]) {
    const auto bent = [=](const int2 at, const uint side) {
        const float curvature = (side < 2 ? across : down).read(uint2(at)).r;
        const float level = disparity.read(uint2(at)).r;
        return curvature * curvature > terms.StepSquared * level * level;
    };
    output.write(marked(depth, prior, terms.First, position, [=](const int2 own, const int2 partner, const uint side) { return bent(own, side) && bent(partner, side); }), position);
}

[[kernel]] void
outline_claim(Write output [[texture(0)]], Read marks [[texture(1)]], Read claims [[texture(2)]], constant OutlineClaim& terms [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float4 mark = marks.read(position);
    const float claimed = terms.First != 0 ? 0.0f : claims.read(position).w;
    output.write(float4(claimed == 0.0f ? mark.x : 0.0f, claimed == 0.0f ? mark.y : 0.0f, mark.z, metal::max(claimed, metal::max(mark.x, mark.y))), position);
}

[[kernel]] void outline_seeds(Write output [[texture(0)]], Read claims [[texture(1)]], const uint2 position [[thread_position_in_grid]]) {
    const float4 claim = claims.read(position);
    const float2 seed = float2(position);
    output.write(float4(claim.x > 0.0f ? seed : float2(-1.0f), claim.y > 0.0f ? seed : float2(-1.0f)), position);
}

[[kernel]] void jump_flood(Write output [[texture(0)]], Read labels [[texture(1)]], constant JumpFlood& terms [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 own = float2(position);
    float4 best = labels.read(position);
    for (int down = -1; down <= 1; ++down) {
        for (int across = -1; across <= 1; ++across) {
            const int2 at = int2(position) + terms.Step * int2(across, down);
            if (metal::any(at < int2(0)) || metal::any(at >= extent_of(labels))) {
                continue;
            }
            const float4 candidate = labels.read(uint2(at));
            const bool nearer = candidate.x >= 0.0f && (best.x < 0.0f || metal::distance(own, candidate.xy) < metal::distance(own, best.xy));
            const bool farther = candidate.z >= 0.0f && (best.z < 0.0f || metal::distance(own, candidate.zw) < metal::distance(own, best.zw));
            best = float4(nearer ? candidate.xy : best.xy, farther ? candidate.zw : best.zw);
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
                         constant OutlinesTerms& terms [[buffer(0)]],
                         const uint2 position [[thread_position_in_grid]]) {
    const float4 seeds = labels.read(position);
    const float2 own = float2(position);
    const float inner = seeds.x >= 0.0f ? metal::distance(own, seeds.xy) : INFINITY;
    const float outer = seeds.z >= 0.0f ? metal::distance(own, seeds.zw) : INFINITY;
    const float cover = inner <= outer ? (seeds.x >= 0.0f ? contour_width(terms, taper, claims.read(uint2(seeds.xy)).z) * (1.0f - terms.Alignment) / 2.0f - inner : 0.0f)
                                       : contour_width(terms, taper, claims.read(uint2(seeds.zw)).z) * (1.0f + terms.Alignment) / 2.0f - outer;
    const float4 held = terms.First != 0 ? float4(0.0f) : layer.read(position);
    output.write(held + (1.0f - held.a) * metal::clamp(cover, 0.0f, 1.0f) * float4(light.read(uint2(0, 0)).rgb, 1.0f), position);
}

[[kernel]] void spread_veiling(Write output [[texture(0)]], constant SpreadVeilingTerms& terms [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const int2 at = int2(position) + int2(terms.Block.Left, terms.Block.Top);
    const int2 size = int2(terms.Block.Width, terms.Block.Height);
    output.write(metal::all(at < size) ? float4(spencer(terms.DegreesPerPixel * metal::length(float2(at - (size - 1) / 2)))) : float4(0.0f), position);
}

[[kernel]] void spread_bokeh(Write output [[texture(0)]], constant SpreadBokehTerms& terms [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 outline = iris_outline(terms.Iris, float2(int2(position) - int2(output.get_width(), output.get_height()) / 2));
    const float4 radii = float4(terms.Radii);
    output.write(float4(iris_tap(terms.Iris, terms.Fringe, outline, radii.r).r,
                        iris_tap(terms.Iris, terms.Fringe, outline, radii.g).g,
                        iris_tap(terms.Iris, terms.Fringe, outline, radii.b).b,
                        iris_tap(terms.Iris, terms.Fringe, outline, radii.a).a),
                 position);
}

[[kernel]] void diffraction_iris(Write output [[texture(0)]], const device DiffractionIrisTerms& terms [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 corner = float2(int2(position) - terms.Side / 2);
    const float sign = (position.x + position.y) % 2 == 0 ? 1.0f : -1.0f;
    output.write(float4(sign * iris_mass(terms.Iris, float(terms.Side) / (2.0f * terms.Iris.Circumradius), 0.0f, float4(corner, corner + 1.0f), terms.Rule)), position);
}

[[kernel]] void diffraction_lines(Write output [[texture(0)]],
                                  Read spectrum [[texture(1)]],
                                  const device DiffractionLines& terms [[buffer(0)]],
                                  constant GridOrigin& origin [[buffer(1)]],
                                  const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    float sum = 0.0f;
    for (int down = int(position.y); down < terms.Block.Height; down += int(output.get_height())) {
        for (int across = 0; across < terms.Block.Width; ++across) {
            sum += diffracted(spectrum, terms, position.x, int2(across, down));
        }
    }
    output.write(float4(sum), position);
}

[[kernel]] void diffraction(Write output [[texture(0)]],
                            Read spectrum [[texture(1)]],
                            Read sums [[texture(2)]],
                            const device DiffractionLines& terms [[buffer(0)]],
                            constant GridOrigin& origin [[buffer(1)]],
                            const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const int2 at = int2(position) + int2(terms.Block.Left, terms.Block.Top);
    const int2 size = int2(terms.Block.Width, terms.Block.Height);
    float3 sum = float3(0.0f);
    for (uint row = 0; metal::all(at < size) && row < terms.Matching.get_width(); ++row) {
        sum += terms.Matching.read(uint2(row, 0)).rgb * diffracted(spectrum, terms, row, at) / sums.read(uint2(row, 0)).r;
    }
    output.write(float4(sum, metal::all(at == (size - 1) / 2) ? 1.0f : 0.0f), position);
}

[[kernel]] void spectral_gain(Write output [[texture(0)]], constant SpectralGain& terms [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 frequency = float2(float(position.x), position.y <= uint(terms.Height / 2) ? float(position.y) : float(int(position.y) - terms.Height)) / float2(terms.Width, terms.Height);
    const float knee = 1.0f / terms.Scale;
    const float reference = metal::pow(1.0f / float(metal::max(terms.Width, terms.Height)), 2.0f) + knee * knee;
    const float gain = metal::all(position == uint2(0)) ? 0.0f : metal::pow((metal::dot(frequency, frequency) + knee * knee) / reference, -terms.Exponent / 4.0f);
    output.write(float4(gain, terms.Coverage, 0.0f, 0.0f), position);
}
