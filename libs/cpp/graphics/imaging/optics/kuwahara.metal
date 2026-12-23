#include <metal_stdlib>

#include "graphics/imaging/grid.h"
#include "graphics/imaging/optics/kuwahara.h"
#include "graphics/shading/color.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/sampling.h"
#include "graphics/shading/varying.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler linear_clamp(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_edge);

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Sector_state {
    metal::float4x4 near;
    metal::float4x4 far;
    float4 weight;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto brush_finish(const metal::texture2d<float, metal::access::read> source, const float4 paint, const uint2 position, const Kuwahara_finish_parameters finish) -> float4 {
    const auto held = [&] {
        constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
        const int2 at = int2(position);
        const float3 across = source.read(edge, at, int2(1, 0)).rgb - source.read(edge, at, int2(-1, 0)).rgb;
        const float3 down = source.read(edge, at, int2(0, 1)).rgb - source.read(edge, at, int2(0, -1)).rgb;
        const float strength = 0.5F * metal::fast::sqrt(metal::length_squared(across) + metal::length_squared(down));
        const float hold = finish.high > finish.low ? metal::smoothstep(finish.low, finish.high, strength) : float(strength >= finish.low);
        return metal::mix(paint, source.read(edge, at), finish.hold * hold);
    };
    const float4 picture = finish.hold > 0.0F ? held() : paint;
    const Canvas_weave_parameters weave = finish.weave;
    const float2 pitch = finish.pitch * float2(1.0F, weave.pitch_ratio);
    const float narrow = metal::min(pitch.x, pitch.y);
    const auto woven = [&] {
        const uint seed = as_type<uint>(weave.seed);
        const float2 grid = (rotation(-weave.rotation) * (float2(position) + 0.5F)) / pitch;
        const int2 yarn = int2(metal::floor(grid));
        const float2 cell = metal::fract(grid) - 0.5F;
        const float2 draws = float2(unit_draws(int4(yarn.x, yarn.y >> 2, 0, 0), seed ^ 0x4C696E65U).x, unit_draws(int4(yarn.x >> 2, yarn.y, 0, 0), seed ^ 0x57656674U).x);
        const float2 slub = metal::fma(float2(weave.slub), 2.0F * draws - 1.0F, float2(1.0F));
        const float tooth = unit_draws(int4(yarn, 0, 0), seed ^ 0x546F6F74U).x - 0.5F;
        const float2 slope = metal::sinpi(2.0F * cell) * metal::cospi(cell.yx) * slub;
        const float2 facing = ((yarn.x + yarn.y) & 1) != 0 ? slope : slope.yx;
        const float strands = metal::dot(facing, float2(weave.raised_yarn, weave.recessed_yarn)) + weave.tooth * tooth;
        const float ripple = finish.relief * metal::smoothstep(2.0F, 4.0F, narrow) * strands;
        return float4(picture.rgb * metal::fast::exp2(ripple), picture.a);
    };
    return finish.relief > 0.0F && narrow > 2.0F ? woven() : picture;
}

inline auto structure_frame(const float4 tensor, const float radius, const float eccentricity) -> float4 {
    const float trace = tensor.x + tensor.z;
    const float2 difference = float2(tensor.z - tensor.x, -2.0F * tensor.y);
    const float spread = metal::fast::length(difference);
    const float stretch = 1.0F + eccentricity * (trace > 0.0F ? metal::saturate(spread / trace) : 0.0F);
    const auto tangent = [&] {
        const float2 doubled = difference / spread;
        const float2 bisector = doubled.x < 0.0F ? float2(metal::abs(doubled.y), metal::copysign(1.0F - doubled.x, doubled.y)) : float2(1.0F + doubled.x, doubled.y);
        return metal::fast::normalize(bisector);
    };
    return float4(spread > 0.0F ? tangent() : float2(1.0F, 0.0F), radius * stretch, radius / stretch);
}

// --- [QUADRANTS]

template <typename Moments>
inline auto calmest(const Moments moments) -> float4 {
    const auto quadrant = [&](const int2 side) {
        const metal::float2x4 pair = moments(side);
        const float3 mean = pair[0].rgb;
        const float3 variance = metal::max(metal::fma(-mean, mean, pair[1].rgb), 0.0F);
        return metal::float2x4(pair[0], float4(metal::dot(variance, float3(1.0F))));
    };
    const auto quieter = [](const metal::float2x4 a, const metal::float2x4 b) { return b[1].x < a[1].x ? b : a; };
    return quieter(quieter(quadrant(int2(-1, 1)), quadrant(int2(1, 1))), quieter(quadrant(int2(-1, -1)), quadrant(int2(1, -1))))[0];
}

template <typename Sample>
inline auto prefix_span(const Sample sample, const int low, const int high, const int fringe, const float extra) {
    const float4 span = sample(high) - sample(low);
    return extra > 0.0F ? metal::fma(float4(extra), sample(fringe + 1) - sample(fringe), span) : span;
}

// --- [SECTORS]

inline auto sector_weights() {
    constexpr float overlap = 0.33F;
    const float cosine = metal::cospi(1.5F / 8.0F);
    const float envelope = (overlap + cosine) / (1.0F - cosine * cosine);
    return [=](const float2 disk) __attribute__((always_inline)) -> metal::float2x4 {
        const float4 projections = float4(disk.x, (disk.x - disk.y) * M_SQRT1_2_F, disk.y, (disk.x + disk.y) * M_SQRT1_2_F);
        const float4 bend = overlap - envelope * projections * projections;
        const float4 swing = float4(projections.zw, -projections.xy);
        const float4 low = metal::max(bend + swing, 0.0F);
        const float4 high = metal::max(bend - swing, 0.0F);
        const float norm = metal::max(metal::length_squared(low) + metal::length_squared(high), FLT_MIN);
        return metal::fast::exp(-2.0F * metal::length_squared(disk)) / norm * metal::float2x4(low * low, high * high);
    };
}

[[gnu::always_inline]] inline auto gathered(const Sector_state held, const metal::float2x4 weight, const metal::float2x3 taps) -> Sector_state {
    const float4 first(taps[0], metal::length_squared(taps[0]));
    const float4 last(taps[1], metal::length_squared(taps[1]));
    const auto added = [&](const metal::float4x4 sums, const float4 lower, const float4 upper) {
        const auto channel = [&](const int i) { return metal::fma(lower, float4(first[i]), metal::fma(upper, float4(last[i]), sums[i])); };
        return metal::float4x4(channel(0), channel(1), channel(2), channel(3));
    };
    return {added(held.near, weight[0], weight[1]), added(held.far, weight[1], weight[0]), held.weight + weight[0] + weight[1]};
}

inline auto reduce_sectors(const Sector_state& state, const float center, const float sharpness) -> float4 {
    const float4 share = 1.0F / state.weight;
    const auto weighted = [&](const metal::float4x4 moments) -> float4 {
        const float4 r = moments[0] * share;
        const float4 g = moments[1] * share;
        const float4 b = moments[2] * share;
        const float4 variance = metal::max(metal::fma(-r, r, metal::fma(-g, g, metal::fma(-b, b, moments[3] * share))), 0.0F);
        const float4 tone = 0.25F + metal::max(center + (r + g + b) * (1.0F / 3.0F), 0.0F);
        const float4 deviation = 28.0F * metal::sqrt(variance) / tone;
        const float4 response = sharpness * metal::log2(metal::max(deviation, FLT_MIN));
        return share * metal::exp2(-metal::max(response, 0.0F)) / (1.0F + metal::exp2(-metal::abs(response)));
    };
    const float4 near = weighted(state.near);
    const float4 far = weighted(state.far);
    return float4((near * state.near + far * state.far).rgb, metal::dot(near + far, state.weight));
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void box_moments(metal::texture2d<float, metal::access::write> mean [[texture(0)]],
    metal::texture2d<float, metal::access::write> square [[texture(1)]],
    metal::texture2d<float, metal::access::sample> values [[texture(2)]],
    metal::texture2d<float, metal::access::sample> squares [[texture(3)]],
    constant Box_moments_parameters& window [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    const bool raw = window.square_values != 0U;
    const uint count = uint(window.reach) + 1U;
    const float2 axis = float2(window.across, window.down);
    const float2 first = float2(position) + 0.5F - float(window.reach) * axis;
    const uint stride = raw ? 1U : 2U;
    const auto sample = [&](const float2 at, const float mass) {
        const float4 value = values.sample(linear_clamp, at);
        return mass * metal::float2x4(value, raw ? value * value : squares.sample(linear_clamp, at));
    };
    const uint along = uint(window.down == 1);
    const bool cardinal = (window.across == 1 && window.down == 0) || (window.across == 0 && window.down == 1);
    const int offset = int(position[along]) - window.reach;
    const int length = int(texture_extent(values)[along]);
    const uint inner = cardinal ? uint(metal::clamp(-offset, 0, int(count))) : 0U;
    const uint end = cardinal ? uint(metal::clamp(length - offset, int(inner), int(count))) : count;
    const auto edge = [&](const uint tap, const uint amount) { return amount > 0U ? sample(first + float(tap) * axis, float(amount)) : metal::float2x4(0.0F); };
    const auto totals = fold(inner, end, stride, edge(0U, inner) + edge(count - 1U, count - end), [&](const uint tap, const metal::float2x4 sum) {
        const float share = float(metal::min(end - tap, stride));
        return sum + sample(first + (float(tap) + 0.5F * (share - 1.0F)) * axis, share);
    });
    const float scale = 1.0F / float(count);
    mean.write(totals[0] * scale, position);
    square.write(totals[1] * scale, position);
}

[[kernel]] void kuwahara_quadrants(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> means [[texture(1)]],
    metal::texture2d<float, metal::access::read> squares [[texture(2)]],
    metal::texture2d<float, metal::access::read> source [[texture(3)]],
    constant Kuwahara_quadrants_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 paint = calmest([&](const int2 side) {
        const uint2 corner = position + metal::select(uint2(0U), uint2(uint(parameters.reach)), side > 0);
        return metal::float2x4(means.read(corner), squares.read(corner));
    });
    output.write(brush_finish(source, paint, position, parameters.finish), position);
}

template <bool Fractional>
[[kernel]] void kuwahara_quadrants_varied(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> integral [[texture(1)]],
    metal::texture2d<float, metal::access::read> squares [[texture(2)]],
    metal::texture2d<float, metal::access::read> source [[texture(3)]],
    constant Kuwahara_quadrants_varied_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const int2 extent = int2(texture_extent(output));
    const float2 uv = (float2(position) + 0.5F) / float2(extent);
    const float requested = metal::max(varied(parameters.reach, uv), 0.0F);
    const float radius = Fractional ? requested : metal::floor(requested);
    const int reach = int(radius);
    const float side = radius + 1.0F;
    const auto box_mean = [&](const metal_table_texture table, const int2 direction) {
        const int2 end = int2(position) + reach * direction;
        const int2 edge = metal::clamp(end, int2(0), extent - 1);
        const int2 low = metal::min(int2(position), edge);
        const int2 high = metal::max(int2(position), edge) + 1;
        const int2 fringe = metal::clamp(end + direction, int2(0), extent - 1);
        const float2 extra = float2(metal::abs(end - edge)) + metal::fract(radius);
        const auto strip = [&](const int y) __attribute__((always_inline)) {
            const auto prefix = [&](const int x) { return x == 0 || y == 0 ? float4(0.0F) : table.read(uint2(int2(x, y) - 1)); };
            return prefix_span(prefix, low.x, high.x, fringe.x, extra.x);
        };
        return prefix_span(strip, low.y, high.y, fringe.y, extra.y) / (side * side);
    };
    const auto moments = [&](const int2 direction) { return metal::float2x4(box_mean(integral, direction), box_mean(squares, direction)); };
    const float4 paint = radius == 0.0F ? source.read(position) : calmest(moments);
    output.write(brush_finish(source, paint, position, parameters.finish), position);
}

INSTANTIATE_KERNEL("kuwahara_quadrants_varied", kuwahara_quadrants_varied, false);
INSTANTIATE_KERNEL("kuwahara_quadrants_fractional", kuwahara_quadrants_varied, true);

[[kernel]] void kuwahara_sectors(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> structure [[texture(2)]],
    constant Kuwahara_sectors_parameters& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    const float4 pixel = source.read(position);
    const float3 straight = unpremultiply(pixel).rgb;
    const float2 uv = (float2(position) + 0.5F) / float2(texture_extent(output));
    const float radius = varied(parameters.radius, uv);
    const float4 frame = structure_frame(structure.read(position), radius, parameters.eccentricity);
    const auto filtered = [&] {
        const metal::float2x2 axes = metal::float2x2(frame.xy / frame.z, float2(-frame.y, frame.x) / frame.w);
        const metal::float2x2 form = axes * metal::transpose(axes);
        const float area = 1.0F / (frame.z * frame.z * frame.w * frame.w);
        const float feather = metal::saturate(metal::abs(frame.z - frame.w));
        const float padding = 0.5F * metal::sqrt(metal::max(metal::length_squared(float2(1.0F) * axes), metal::length_squared(float2(1.0F, -1.0F) * axes)));
        const float support = 1.0F + (feather > 0.0F ? padding : 0.0F);
        const int2 bound = int2(metal::floor(float2(metal::length(frame.zw * frame.xy), metal::length(frame.zw * frame.yx)) + 0.5F));
        const auto row = [&](const int down) -> int2 {
            const float middle = -form[0].y * float(down);
            const float dy = float(down);
            const float reach = metal::sqrt(metal::max(metal::fma(-area * dy, dy, support * support * form[0].x), 0.0F));
            const float2 ends = (middle + float2(-reach, reach)) / form[0].x;
            return metal::clamp(int2(float2(metal::ceil(ends.x), metal::floor(ends.y))), -bound.x, bound.x);
        };
        const auto weights = sector_weights();
        const auto tap = [&](const int2 offset) __attribute__((always_inline)) -> float3 {
            const float4 sample = clamped(source, int2(position) + offset);
            return (unpremultiply(sample).rgb - straight) * metal::saturate(sample.a / pixel.a);
        };
        const Sector_state center = gathered(Sector_state{}, weights(float2(0.0F)) * 0.5F, metal::float2x3(0.0F));
        const auto sectors = fold(0U, uint(bound.y + 1), 1U, center, [&](const uint y, const Sector_state held) {
            const int2 span = row(int(y));
            const int low = y == 0U ? 1 : span.x;
            const uint columns = uint(metal::max(0, span.y - low + 1));
            return fold(0U, columns, 1U, held, [&](const uint x, const Sector_state sum) {
                const int2 at(low + int(x), int(y));
                const float2 disk = float2(at) * axes;
                const float distance = metal::length(disk);
                const auto softened = [&] {
                    const float2 gradient = metal::abs(axes * disk);
                    return metal::saturate(0.5F + safe_div((1.0F - distance) * distance, gradient.x + gradient.y));
                };
                const float hard = float(distance <= 1.0F);
                const float coverage = feather > 0.0F ? metal::mix(hard, softened(), feather) : hard;
                return coverage > 0.0F ? gathered(sum, weights(disk) * coverage, metal::float2x3(tap(at), tap(-at))) : sum;
            });
        });
        const float4 total = reduce_sectors(sectors, metal::dot(straight, float3(1.0F / 3.0F)), parameters.sharpness);
        return total.w > 0.0F ? float4(metal::fma(total.rgb, float3(pixel.a / total.w), pixel.rgb), pixel.a) : pixel;
    };
    const float4 paint = pixel.a > 0.0F && metal::max(frame.z, frame.w) > 0.5F ? filtered() : pixel;
    output.write(brush_finish(source, paint, position, parameters.finish), position);
}

[[kernel]] void brush_resolve(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> paint [[texture(2)]],
    metal::texture2d<float> structure [[texture(3)]],
    constant Brush_resolve_parameters& brush [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    constexpr metal::sampler flow_sampler(metal::coord::normalized, metal::filter::linear, metal::address::clamp_to_edge);
    const uint2 position = grid_position(origin);
    const float2 extent = float2(texture_extent(output));
    const float4 pixel = source.read(position);
    const float2 cells = float2(texture_extent(paint));
    const float2 center = float2(position) + 0.5F;
    const float2 at = center * cells / extent - 0.5F;
    const float2 corner = metal::floor(at);
    const float2 blend = at - corner;
    const float3 straight = unpremultiply(pixel).rgb;
    const float tone = 0.05F + metal::max(metal::dot(straight, float3(1.0F / 3.0F)), 0.0F);
    const auto agreed = [&](const int2 offset) __attribute__((always_inline)) {
        const float4 color = unpremultiply(clamped(paint, int2(corner) + offset));
        const float2 tent = metal::select(1.0F - blend, blend, bool2(offset));
        const float3 apart = (color.rgb - straight) / tone;
        const float agreement = metal::fast::exp(-4.0F * metal::length_squared(apart)) + 1e-4F;
        return float4(color.rgb, 1.0F) * (tent.x * tent.y * color.a * agreement);
    };
    const auto grain = [&](const float2 point) __attribute__((always_inline)) {
        const float2 lattice = point / brush.bristle;
        const int2 cell = int2(metal::floor(lattice));
        const float2 fraction = lattice - float2(cell);
        const float2 smooth = fraction * fraction * (3.0F - 2.0F * fraction);
        const auto draw = [&](const int2 shift) { return unit_draws(int4(cell + shift, 0, 0), 0x42727368U).x; };
        return metal::mix(metal::mix(draw(int2(0, 0)), draw(int2(1, 0)), smooth.x), metal::mix(draw(int2(0, 1)), draw(int2(1, 1)), smooth.x), smooth.y);
    };

    struct Trace {
        float4 walker;
        float2 grain;
    };

    const auto relief = [&] {
        const float4 frame = structure_frame(structure.sample(flow_sampler, center / extent), 1.0F, 1.0F);
        const uint steps = uint(metal::ceil(brush.length / brush.bristle));
        const float start = grain(center);
        const auto walked = [&](const uint step, const Trace held) {
            const float reach = metal::min(brush.bristle, brush.length - float(step) * brush.bristle);
            const float2 point = metal::fma(held.walker.zw, float2(reach), held.walker.xy);
            const float sampled = grain(point);
            const auto turned = [&] {
                const float2 tangent = structure_frame(structure.sample(flow_sampler, point / extent), 1.0F, 0.0F).xy;
                return float4(point, metal::dot(tangent, held.walker.zw) < 0.0F ? -tangent : tangent);
            };
            return Trace{step + 1U < steps ? turned() : held.walker, float2(sampled, metal::fma(reach, held.grain.x + sampled, held.grain.y))};
        };
        const auto traced = [&](const float side) { return fold(0U, steps, 1U, Trace{float4(center, side * frame.xy), float2(start, 0.0F)}, walked).grain.y; };
        const float mean = (traced(1.0F) + traced(-1.0F)) / (4.0F * brush.length);
        const float coherence = metal::smoothstep(0.15F, 0.6F, frame.z - 1.0F);
        return metal::fast::exp2(0.5F * brush.impasto * coherence * metal::clamp(2.5F * (mean - 0.5F), -1.0F, 1.0F));
    };
    const auto painted = [&] {
        const float4 sum = agreed(int2(0, 0)) + agreed(int2(1, 0)) + agreed(int2(0, 1)) + agreed(int2(1, 1));
        const float gain = brush.impasto > 0.0F && brush.length > 0.0F && brush.bristle >= 1.0F ? relief() : 1.0F;
        return brush_finish(source, float4(safe_div(sum.rgb, float3(sum.a), straight) * (gain * pixel.a), pixel.a), position, brush.finish);
    };
    output.write(pixel.a > 0.0F ? painted() : pixel, position);
}
