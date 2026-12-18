#include <metal_stdlib>

#include "graphics/imaging/optics/kuwahara.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"
#include "graphics/shading/varying.h"

#pragma METAL fp math_mode(relaxed)

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr metal::sampler linear_clamp(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_edge);

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Sector_state {
    metal::float3x4 near;
    metal::float3x4 far;
    metal::float3x4 near_squares;
    metal::float3x4 far_squares;
    float4 weight;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Read>
inline auto brush_finish(const float4 paint, const uint2 position, const Kuwahara_finish_parameters finish, const Read read) -> float4 {
    const auto held = [&] {
        const int2 at = int2(position);
        const float3 across = read(at + int2(1, 0)).rgb - read(at - int2(1, 0)).rgb;
        const float3 down = read(at + int2(0, 1)).rgb - read(at - int2(0, 1)).rgb;
        const float strength = 0.5F * metal::fast::sqrt(metal::length_squared(across) + metal::length_squared(down));
        const float hold = finish.high > finish.low ? metal::smoothstep(finish.low, finish.high, strength) : float(strength >= finish.low);
        return metal::mix(paint, read(at), finish.hold * hold);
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
inline auto prefix_span(const Sample sample, const int low, const int high, const int edge, const float extra) -> float4 {
    const float4 first = sample(low);
    const float4 last = sample(high);
    const float4 span = last - first;
    const auto border = [&] { return edge == low ? sample(low + 1) - first : last - sample(high - 1); };
    return extra > 0.0F ? metal::fma(float4(extra), border(), span) : span;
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

inline auto accrued(const metal::float3x4 sums, const metal::float2x4 weight, const metal::float2x3 taps) -> metal::float3x4 {
    return [&](const auto... channel) { return metal::float3x4(metal::fma(weight[0], float4(taps[0][channel]), metal::fma(weight[1], float4(taps[1][channel]), sums[channel]))...); }(0, 1, 2);
}

[[gnu::always_inline]] inline auto gathered(const Sector_state held, const metal::float2x4 weight, const metal::float2x3 taps) -> Sector_state {
    const metal::float2x4 mirrored = metal::float2x4(weight[1], weight[0]);
    const metal::float2x3 squares = metal::float2x3(taps[0] * taps[0], taps[1] * taps[1]);
    return Sector_state{
        accrued(held.near, weight, taps),
        accrued(held.far, mirrored, taps),
        accrued(held.near_squares, weight, squares),
        accrued(held.far_squares, mirrored, squares),
        held.weight + weight[0] + weight[1]
    };
}

inline auto reduce_sectors(const Sector_state& state, const float sharpness) -> float4 {
    const float4 share = 1.0F / state.weight;
    const auto weighted = [&](const metal::float3x4 sums, const metal::float3x4 squares) -> float4 {
        const float4 mean_r = sums[0] * share;
        const float4 mean_g = sums[1] * share;
        const float4 mean_b = sums[2] * share;
        const float4 variance =
            metal::max(squares[0] * share - mean_r * mean_r, 0.0F) + metal::max(squares[1] * share - mean_g * mean_g, 0.0F) + metal::max(squares[2] * share - mean_b * mean_b, 0.0F);
        const float4 tone = 0.25F + metal::max((mean_r + mean_g + mean_b) * (1.0F / 3.0F), 0.0F);
        const float4 normalized = metal::min(28.0F * metal::fast::sqrt(variance) / tone, 16.0F);
        return share / (1.0F + metal::fast::powr(metal::max(normalized, FLT_MIN), float4(sharpness)));
    };
    const float4 near = weighted(state.near, state.near_squares);
    const float4 far = weighted(state.far, state.far_squares);
    return float4(near * state.near + far * state.far, metal::dot(near + far, state.weight));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void box_moments(metal::texture2d<float, metal::access::write> mean [[texture(0)]],
    metal::texture2d<float, metal::access::write> square [[texture(1)]],
    metal::texture2d<float, metal::access::sample> values [[texture(2)]],
    metal::texture2d<float, metal::access::sample> squares [[texture(3)]],
    constant Box_moments_parameters& window [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const bool raw = window.square_values != 0U;
    const int count = window.reach + 1;
    const float2 axis = float2(window.across, window.down);
    const float2 first = float2(position) + 0.5F - float(window.reach) * axis;
    const int stride = raw ? 1 : 2;
    const auto done = [&](const float4 values_sum, const float4 squares_sum) -> uint {
        const float scale = 1.0F / float(count);
        mean.write(values_sum * scale, position);
        square.write(squares_sum * scale, position);
        return 0U;
    };
    const auto summed = [&](const auto& self, const float4 values_sum, const float4 squares_sum, const int tap) -> uint {
        const float share = float(metal::min(count - tap, stride));
        const float2 at = first + (float(tap) + 0.5F * (share - 1.0F)) * axis;
        const float4 value = share * values.sample(linear_clamp, at);
        const float4 next_values = values_sum + value;
        const float4 next_squares = squares_sum + (raw ? value * value : share * squares.sample(linear_clamp, at));
        return tap + stride < count ? self(self, next_values, next_squares, tap + stride) : done(next_values, next_squares);
    };
    (void)summed(summed, float4(0.0F), float4(0.0F), 0);
}

[[kernel]] void kuwahara_quadrants(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> means [[texture(1)]],
    metal::texture2d<float, metal::access::read> squares [[texture(2)]],
    metal::texture2d<float, metal::access::read> source [[texture(3)]],
    constant Kuwahara_quadrants_parameters& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float4 paint = calmest([&](const int2 side) {
        const uint2 corner = position + metal::select(uint2(0U), uint2(uint(parameters.reach)), side > 0);
        return metal::float2x4(means.read(corner), squares.read(corner));
    });
    output.write(brush_finish(paint, position, parameters.finish, [&](const int2 tap) { return clamped(source, tap); }), position);
}

[[kernel]] void kuwahara_quadrants_varied(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> integral [[texture(1)]],
    metal::texture2d<float, metal::access::read> squares [[texture(2)]],
    metal::texture2d<float, metal::access::read> source [[texture(3)]],
    constant Kuwahara_quadrants_varied_parameters& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const int2 extent = int2(texture_extent(output));
    const float2 uv = (float2(position) + 0.5F) / float2(extent);
    const int reach = metal::max(0, int(metal::floor(varied(parameters.reach, uv))));
    const float area = (float(reach) + 1.0F) * (float(reach) + 1.0F);
    const auto box_mean = [&](const metal_table_texture table, const int2 direction) {
        const int2 end = int2(position) + reach * direction;
        const int2 edge = metal::clamp(end, int2(0), extent - 1);
        const int2 low = metal::min(int2(position), edge);
        const int2 high = metal::max(int2(position), edge) + 1;
        const float2 extra = float2(metal::abs(end - edge));
        const auto strip = [&](const int y) __attribute__((always_inline)) {
            const auto prefix = [&](const int x) { return x == 0 || y == 0 ? float4(0.0F) : table.read(uint2(int2(x, y) - 1)); };
            return prefix_span(prefix, low.x, high.x, edge.x, extra.x);
        };
        return prefix_span(strip, low.y, high.y, edge.y, extra.y) / area;
    };
    const auto moments = [&](const int2 direction) { return metal::float2x4(box_mean(integral, direction), box_mean(squares, direction)); };
    const float4 paint = reach == 0 ? source.read(position) : calmest(moments);
    output.write(brush_finish(paint, position, parameters.finish, [&](const int2 tap) { return clamped(source, tap); }), position);
}

[[kernel]] void kuwahara_sectors(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> structure [[texture(2)]],
    constant Kuwahara_sectors_parameters& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const float4 pixel = source.read(position);
    const float2 uv = (float2(position) + 0.5F) / float2(texture_extent(output));
    const float radius = varied(parameters.radius, uv);
    const float4 frame = structure_frame(structure.read(position), radius, parameters.eccentricity);
    const auto filtered = [&] {
        const metal::float2x2 axes = metal::float2x2(frame.xy / frame.z, float2(-frame.y, frame.x) / frame.w);
        const metal::float2x2 form = axes * metal::transpose(axes);
        const float area = 1.0F / (frame.z * frame.z * frame.w * frame.w);
        const int stride = metal::max(1, int(metal::ceil(metal::fast::sqrt(frame.z * frame.w) / 6.0F)));
        const int bottom = int(metal::fast::length(frame.zw * frame.yx) + 1e-3F);
        const auto row = [&](const int down) __attribute__((always_inline)) -> int3 {
            const float middle = -form[0].y * float(down);
            const float reach = metal::fast::sqrt(metal::max(form[0].x - area * float(down * down), 0.0F));
            const float2 ends = (middle + float2(-reach, reach)) / form[0].x + float2(-1e-3F, 1e-3F);
            const int low = int(metal::ceil(ends.x / float(stride))) * stride;
            const int high = int(metal::floor(ends.y / float(stride))) * stride;
            return int3(low, down, high);
        };
        const auto weights = sector_weights();
        const auto tap = [&](const int2 offset) __attribute__((always_inline)) -> float3 { return clamped(source, int2(position) + offset).rgb; };
        const auto fold = [&](const auto& self, const Sector_state state, const int3 at) -> float4 {
            const float2 disk = float2(at.xy) * axes;
            return at.y <= bottom ? self(self,
                                        at.x <= at.z && metal::length_squared(disk) <= 1.0F ? gathered(state, weights(disk), metal::float2x3(tap(at.xy), tap(-at.xy))) : state,
                                        at.x < at.z ? at + int3(stride, 0, 0) : row(at.y + stride))
                                  : reduce_sectors(state, parameters.sharpness);
        };
        const float4 total = fold(fold, gathered(Sector_state{}, weights(float2(0.0F)) * 0.5F, metal::float2x3(pixel.rgb, pixel.rgb)), int3(stride, 0, row(0).z));
        return total.w > 0.0F ? float4(total.rgb / total.w, pixel.a) : pixel;
    };
    const float4 paint = metal::max(frame.z, frame.w) >= 1.0F ? filtered() : pixel;
    output.write(brush_finish(paint, position, parameters.finish, [&](const int2 tap) { return clamped(source, tap); }), position);
}

[[kernel]] void brush_resolve(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> paint [[texture(2)]],
    metal::texture2d<float> structure [[texture(3)]],
    constant Brush_resolve_parameters& brush [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    constexpr metal::sampler flow_sampler(metal::coord::normalized, metal::filter::linear, metal::address::clamp_to_edge);
    const uint2 position = grid_position(within, origin);
    const float2 extent = float2(texture_extent(output));
    const float4 pixel = source.read(position);
    const float2 cells = float2(texture_extent(paint));
    const float2 at = (float2(position) + 0.5F) * cells / extent - 0.5F;
    const float2 corner = metal::floor(at);
    const float2 blend = at - corner;
    const float tone = 0.05F + metal::max(metal::dot(pixel.rgb, float3(1.0F / 3.0F)), 0.0F);
    const auto agreed = [&](const int index) __attribute__((always_inline)) {
        const int2 offset = int2(index & 1, index >> 1);
        const float4 color = clamped(paint, int2(corner) + offset);
        const float2 tent = metal::select(1.0F - blend, blend, bool2(offset));
        const float3 apart = (color.rgb - pixel.rgb) / tone;
        return float4(color.rgb, 1.0F) * (tent.x * tent.y * (metal::fast::exp(-4.0F * metal::length_squared(apart)) + 1e-4F));
    };
    const float4 gathered = agreed(0) + agreed(1) + agreed(2) + agreed(3);
    const float3 stroke = gathered.rgb / gathered.a;
    const auto grain = [&](const float2 point) __attribute__((always_inline)) {
        const float2 lattice = point / brush.bristle;
        const int2 cell = int2(metal::floor(lattice));
        const float2 fraction = lattice - metal::floor(lattice);
        const float2 smooth = fraction * fraction * (3.0F - 2.0F * fraction);
        const auto draw = [&](const int2 shift) { return unit_draws(int4(cell + shift, 0, 0), 0x42727368U).x; };
        return metal::mix(metal::mix(draw(int2(0, 0)), draw(int2(1, 0)), smooth.x), metal::mix(draw(int2(0, 1)), draw(int2(1, 1)), smooth.x), smooth.y);
    };
    const float reach = brush.length / 8.0F;
    const auto streamline = [&](const auto& self, const float4 walker, const float sum, const uint step) __attribute__((always_inline)) -> float {
        const float2 point = metal::fma(walker.zw, float2(reach), walker.xy);
        const float total = sum + grain(point);
        const auto turned = [&] {
            const float2 tangent = structure_frame(structure.sample(flow_sampler, point / extent), 1.0F, 0.0F).xy;
            return float4(point, metal::dot(tangent, walker.zw) < 0.0F ? -tangent : tangent);
        };
        return step + 1U < 8U ? self(self, turned(), total, step + 1U) : total;
    };
    const float4 frame = structure_frame(structure.sample(flow_sampler, (float2(position) + 0.5F) / extent), 1.0F, 1.0F);
    const auto traced = [&](const float side) __attribute__((always_inline)) { return streamline(streamline, float4(float2(position) + 0.5F, side * frame.xy), 0.0F, 0U); };
    const auto relief = [&] {
        const float mean = (traced(1.0F) + traced(-1.0F) + grain(float2(position) + 0.5F)) / 17.0F;
        const float coherence = metal::smoothstep(0.15F, 0.6F, frame.z - 1.0F);
        return float3(stroke * metal::fast::exp2(0.5F * brush.impasto * coherence * metal::clamp(2.5F * (mean - 0.5F), -1.0F, 1.0F)));
    };
    const float4 painted = float4(brush.impasto > 0.0F && brush.length > 0.0F ? relief() : stroke, pixel.a);
    output.write(brush_finish(painted, position, brush.finish, [&](const int2 tap) { return clamped(source, tap); }), position);
}
