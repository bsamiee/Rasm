#include <metal_stdlib>

#include "data/parameters/vectors.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#include "motion_blur.h"

#pragma METAL fp math_mode(safe)

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [MOTIONS]

[[kernel]] void imaging_motion_extremes(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> motion [[texture(1)]],
    constant shading_motion_field& field [[buffer(0)]],
    constant imaging_motion_tiles& tiles [[buffer(1)]],
    const uint2 group [[dispatch_threads_per_threadgroup]],
    const uint lane [[thread_index_in_simdgroup]]) {
    constexpr uint most_texels = uint(imaging_motion_tile_limit) * uint(imaging_motion_tile_limit);
    const uint2 position = grid_position() / group;
    const uint side = tiles.tile;
    const uint2 extent(tiles.width, tiles.height);
    const int2 before = int2(imaging_motion_tiles(tiles).before());
    const auto reader = graphics::shading::Motion_reader::over(motion, field, float2(extent));
    const auto farthest = [&](const float2 from) {
        const float3 own = fold_share<most_texels>(side * side, Worker::active(), float3(from, 0.0F), [&](const uint index, const float3 held) {
            const int2 at = int2(position * side + uint2(index % side, index / side)) - before;
            const graphics::shading::Motion found = reader(float2(at) + 0.5F, 1.0F);
            const float apart = metal::all(at >= 0 && at < int2(extent)) && found.confidence > 0.0F ? metal::distance(found.offset, from) : 0.0F;
            return apart > held.z ? float3(found.offset, apart) : held;
        });
        return metal::simd_shuffle(own.xy, ushort(metal::simd_min(own.z == metal::simd_max(own.z) ? lane : UINT_MAX)));
    };
    const float2 fastest = farthest(float2(0.0F));
    const float2 other = farthest(fastest);
    metal::simd_is_first() ? output.write(float4(fastest, other), position) : void();
}

[[kernel]] void imaging_motion_choices(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> extremes [[texture(1)]], constant imaging_motion_tiles& tiles [[buffer(0)]]) {
    constexpr uint most = uint(imaging_motion_choice_limit);
    constexpr uint window = 2U * uint(imaging_motion_neighbor_limit) + 3U;
    constexpr float least_share = 0.125F;
    const uint2 position = grid_position();
    const uint2 cells = texture_extent(extremes);
    const int2 cell(int(position.x), int(position.y % cells.y));
    const uint pair = position.y / cells.y;
    const float side = float(tiles.tile);
    const float2 span(tiles.span);
    const int margin = int(metal::ceil(tiles.reach / side)) + 1;
    const int2 low = metal::max(cell - margin, 0);
    const uint2 count = uint2(metal::min(cell + margin, int2(cells) - 1) - low + 1);
    const auto crosses = [&](const float2 velocity, const int2 from) {
        const float2 gap = float2(cell - from) * side;
        const float2 inverse = 1.0F / velocity;
        const float2 first = (gap - side - 0.5F) * inverse;
        const float2 second = (gap + side + 0.5F) * inverse;
        const float2 enters = metal::min(first, second);
        const float2 leaves = metal::max(first, second);
        return metal::max3(enters.x, enters.y, span.x) <= metal::min3(leaves.x, leaves.y, span.y);
    };
    const auto chosen =
        fold(Steps<most>(2U * pair + 2U), metal::array<float2, most>{{float2(NAN), float2(NAN), float2(NAN), float2(NAN)}}, [&](const uint pick, const metal::array<float2, most> held) {
            const float least = pick == 0U ? -1.0F : safe_div(1.0F, span.y - span.x, INFINITY);
            const auto compared = [&](const float3 best, const float2 velocity, const int2 from) {
                const float speed = metal::length(velocity);
                const float apart =
                    pick == 0U ? speed
                               : fold(Steps<most>(pick), INFINITY, [&](const uint index, const float nearest) { return metal::precise::fmin(nearest, metal::distance(held[index], velocity)); });
                return apart > best.z && (pick == 0U || apart > least_share * speed) && crosses(velocity, from) ? float3(velocity, apart) : best;
            };
            const float3 best = fold(Steps<window * window>(count.x * count.y), float3(NAN, NAN, least), [&](const uint index, const float3 kept) {
                const int2 from = low + int2(uint2(index % count.x, index / count.x));
                const float4 stored = extremes.read(uint2(from));
                return compared(compared(kept, stored.xy, from), stored.zw, from);
            });
            metal::array<float2, most> next = held;
            next[pick] = best.xy;
            return next;
        });
    output.write(float4(chosen[2U * pair], chosen[2U * pair + 1U]), position);
}

// --- [EXPOSURE]

[[kernel]] void imaging_motion_blur_expose(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> source [[texture(1)]],
    metal::texture2d<float> motion [[texture(2)]],
    metal::texture2d<float, metal::access::read> choices [[texture(3)]],
    metal::texture2d<float, metal::access::read> depth [[texture(4)]],
    metal::texture2d<float, metal::access::read> behind [[texture(5)]],
    metal::texture2d<float, metal::access::read> exposed [[texture(6)]],
    constant imaging_motion_blur& record [[buffer(0)]],
    constant imaging_motion_tiles& stated [[buffer(1)]]) {
    struct Exposure {
        float4 light;
        float open;
    };

    const uint2 position = grid_position();
    const imaging_motion_blur blur = record;
    const imaging_motion_tiles tiles = stated;
    const constant auto* const poses = reinterpret_cast<const constant packed_float4x4*>(&stated + 1U);
    const float2 extent = float2(texture_extent(output));
    const float2 at = graphics::shading::sample_position(position);
    const uint2 origin(tiles.origin.x, tiles.origin.y);
    const float2 shown = float2(origin) + at;
    const Moving_picture<Stored_depth> moving{source, graphics::shading::Motion_reader::over(motion, blur.motion, extent), choices, {depth, blur.depth}, tiles, blur.discontinuity};
    const uint last = metal::max(blur.poses, 1U) - 1U;
    const auto turned = [&](const float seconds) {
        const float along = float(last) * metal::saturate(safe_div(seconds - tiles.span.x, tiles.span.y - tiles.span.x));
        const uint first = uint(along);
        const auto posed = [&](const uint pose) { return transform(poses[metal::min(pose, last)]) * float4(shown, 0.0F, 1.0F); };
        const float4 place = metal::mix(posed(first), posed(first + 1U), along - float(first));
        return place.xy / place.w - float2(origin);
    };
    const float longest = last > 0U ? float(blur.taps) : moving.longest(at, moving.velocity(at).offset);
    const Steps<uint(imaging_motion_blur_tap_limit)> steps(metal::clamp(metal::ceil(longest), 1.0F, float(blur.taps)));
    const float phase = steps.count > 1U ? sample_sequence(origin + position, blur.seed.draw, seeded({blur.seed.seed, 0U, blur.seed.stream}))(0U).square.x : 0.5F;
    const bool layered = !metal::is_null_texture(behind);
    const Exposure sum = fold(steps, Exposure{float4(0.0F), 0.0F}, [&](const uint step, const Exposure held) {
        const float light = metal::mix(blur.light.x, blur.light.y, (float(step) + phase) / float(steps.count));
        const float seconds = imaging_shutter_moment(blur.shutter, light, packed_float2(shown / float2(float(tiles.whole.x), float(tiles.whole.y))));
        const float2 place = turned(seconds);
        const float2 own = moving.velocity(place).offset;
        const Moved_light seen = moving.seen(place, own, seconds);
        const float rest = 1.0F - seen.share;
        return Exposure{held.light + seen.light + (!layered && rest > 0.0F ? rest * moving.uncovered(place, own, seconds) : float4(0.0F)), held.open + 1.0F - seen.light.a};
    });
    const float4 mean = (sum.light + (layered ? sum.open * behind.read(position) : float4(0.0F))) / float(steps.count);
    const float before = safe_div(float(blur.light.x), float(blur.light.y));
    output.write(before > 0.0F ? metal::mix(mean, read_or(exposed, position, mean), before) : mean, position);
}
