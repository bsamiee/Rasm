#include <metal_stdlib>

#include "codecs.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "jpeg.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_codec_vectors(metal::texture2d<float, metal::access::write> vectors [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float> motion [[texture(2)]],
    metal::texture2d<float, metal::access::read> before [[texture(3)]],
    constant Codec_motion& parameters [[buffer(0)]]) {
    struct Block {
        float2 vector;
        float confidence;
        float spread;
        uint side;
    };

    constexpr uint taps = 8U;
    constexpr uint divisions = 3U;
    const Codec_motion record = parameters;
    const uint2 cell = grid_position();
    const auto moved = shading::Motion_reader::over(motion, record.field, float2(texture_extent(picture)));
    const auto measured = [&](const uint side, const float reach) {
        const float2 center = (float2(cell * uint(codec_limit_cell) / side) + 0.5F) * float(side);
        const float4 sums = fold(Steps<taps * taps>(), float4(0.0F), [&](const uint tap, const float4 held) {
            const float2 place = (float2(tap % taps, tap / taps) + 0.5F) / float(taps) - 0.5F;
            const shading::Motion found = moved(center + reach * float(side) * place, -record.interval);
            return held + found.confidence * float4(found.offset, metal::length_squared(found.offset), 1.0F);
        });
        const float2 mean = safe_div(sums.xy, float2(sums.w));
        return Block{mean, sums.w / float(taps * taps), metal::sqrt(metal::max(safe_div(sums.z, sums.w) - metal::length_squared(mean), 0.0F)), side};
    };
    const uint2 sides = metal::clamp(uint2(record.largest, record.smallest), uint(codec_limit_cell), uint(codec_limit_block));
    const Block block = fold(
        Steps<divisions>(metal::subsat(metal::ctz(sides.x), metal::ctz(sides.y))),
        measured(sides.x, 1.0F),
        [&](const uint, const Block held) { return measured(held.side / 2U, 1.0F); },
        [&](const Block held) { return held.spread > record.spread; });
    const auto guessed = [&] {
        switch (record.unknown) {
        case codec_unknown_motion_still:
            return float2(0.0F);
        case codec_unknown_motion_kept:
            return read_or(before, cell, float4(0.0F)).xy;
        case codec_unknown_motion_neighboring:
            return measured(block.side, 3.0F).vector;
        }
    };
    const bool repeats = (record.moment & codec_moment_flags_repeated) != 0U && !metal::is_null_texture(before);
    const float2 vector = block.confidence >= record.known && block.confidence > 0.0F ? block.vector : guessed();
    const float confidence = moved.cut((float2(cell) + 0.5F) * float(codec_limit_cell)) ? -1.0F : block.confidence;
    vectors.write(repeats ? before.read(cell) : float4(record.precision > 0.0F ? metal::rint(record.precision * vector) / record.precision : vector, confidence, float(block.side)), cell);
}

[[kernel, required_threads_per_threadgroup(jpeg_limit_tile_width, jpeg_limit_tile_height, 1)]] void imaging_codec_prediction(metal::texture2d<float, metal::access::write> shown [[texture(0)]],
    metal::texture2d<float, metal::access::write> encoded [[texture(1)]],
    metal::texture2d<float, metal::access::read> picture [[texture(2)]],
    metal::texture2d<float, metal::access::read> vectors [[texture(3)]],
    metal::texture2d<float, metal::access::read> encoded_before [[texture(4)]],
    metal::array<metal::texture2d<float, metal::access::read>, codec_limit_references> shown_before [[texture(5)]],
    constant Codec_prediction& parameters [[buffer(0)]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint own [[thread_index_in_threadgroup]],
    const uint lane [[thread_index_in_simdgroup]],
    const uint lanes [[threads_per_simdgroup]],
    const uint wave [[simdgroup_index_in_threadgroup]],
    const uint waves [[simdgroups_per_threadgroup]]) {
    threadgroup float4 texels[jpeg::tile_texels];
    threadgroup float samples[jpeg::tile_samples];
    constexpr Texture_filter cubic{metal_sampling_code_cubic, 2, metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp};
    const Codec_prediction record = parameters;
    const uint2 position = grid_position();
    const uint2 extent = texture_extent(shown);
    const float4 still(0.0F, 0.0F, 1.0F, float(codec_limit_macroblock));
    const float4 motion = metal::is_null_texture(vectors) ? still : vectors.read(metal::min(position / uint(codec_limit_cell), texture_extent(vectors) - 1U));
    const Codec_block block = record.block(position, extent, motion);
    const uint stored = fold(Steps<codec_limit_references>(), 0U, [&](const uint index, const uint held) { return held + uint(!metal::is_null_texture(shown_before[index])); });
    const uint older = stored > 1U && block.age.x > 0.0F ? 1U + metal::min(uint(block.age.y * float(stored - 1U)), stored - 2U) : 0U;
    const auto followed = [&](const metal::texture2d<float, metal::access::read> from, const float2 vector) { return sampled(from, shading::sample_position(position) + vector, cubic); };
    const float4 now = clamped(picture, int2(position));
    const float4 guess = stored == 0U ? float4(0.0F) : followed(shown_before[older], block.held ? float2(0.0F) : block.vector);
    const float4 expected = metal::is_null_texture(encoded_before) ? guess : followed(encoded_before, motion.xy);
    const auto changed = [&] {
        constexpr float macroblock_texels = float(uint(codec_limit_macroblock) * uint(codec_limit_macroblock));
        const float2 side(local.x < uint(codec_limit_macroblock), local.x >= uint(codec_limit_macroblock));
        const float3 apart = metal::abs(now.rgb - expected.rgb);
        threadgroup float2* const sums = reinterpret_cast<threadgroup float2*>(texels);
        const float2 total = group_reduced(
            jpeg::white * metal::max3(apart.r, apart.g, apart.b) * side,
            float2(0.0F),
            sums,
            sums[group_waves],
            {wave, waves},
            [](const float2 share) { return metal::simd_sum(share); },
            [](const float2 first, const float2 second) { return first + second; });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        return metal::dot(side, total) / macroblock_texels;
    };
    const float change = record.damage.arrives.value > 0.0F ? changed() : 0.0F;
    const bool arriving = block.change > 0.0F && change >= block.change;
    const bool whole = stored == 0U || block.sent || arriving;
    const bool forced = stored == 0U || block.forced || arriving;
    const float4 base = whole ? float4(0.0F) : expected;
    const float3 codes = jpeg::white * jpeg::split(now.rgb - base.rgb);
    const float3 sent = jpeg::recoded(jpeg::Coding(record.correction), float4(codes, 0.0F) + jpeg::level, texels, samples, local, own, {lane, lanes}, {wave, waves}).xyz - jpeg::level;
    const auto rounded = [](const float3 signal) { return metal::rint(metal::clamp(jpeg::joined(signal), 0.0F, jpeg::white)) / jpeg::white; };
    const float3 old = jpeg::white * jpeg::split(guess.rgb);
    const bool3 arrives = forced ? bool3(true) : block.arrives;
    const float3 signal = metal::select(old + jpeg::white * block.shift, whole ? sent : old + sent, arrives);
    const float alpha = metal::saturate(arrives.x ? now.a + (whole ? 0.0F : guess.a - expected.a) : guess.a);
    const bool covered = metal::all(position < extent);
    covered ? shown.write(block.held && !forced ? guess : float4(rounded(signal), alpha), position) : void();
    covered ? write_bound(encoded, float4(rounded(jpeg::white * jpeg::split(base.rgb) + sent), now.a), position) : void();
}

[[kernel]] void imaging_codec_smoothing(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> blocks [[texture(1)]],
    constant Codec_prediction& parameters [[buffer(0)]],
    constant uint& axis [[buffer(1)]]) {
    constexpr int side = int(jpeg::side);
    constexpr uint taps = 6U;
    constexpr metal::array<metal::array<float, taps>, 4U> shares{
        {{{1.0F, 2.0F, 2.0F, 2.0F, 1.0F, 0.0F}}, {{0.0F, 2.0F, 2.0F, 2.0F, 2.0F, 0.0F}}, {{0.0F, 1.0F, 1.0F, 1.0F, 3.0F, 2.0F}}, {{0.0F, 0.0F, 0.0F, 0.0F, 0.0F, 8.0F}}}
    };
    const uint2 position = grid_position();
    const int2 step = axis == 0U ? int2(1, 0) : int2(0, 1);
    const int place = int(position[axis]);
    const int edge = (place + side / 2) / side * side;
    const bool after = place >= edge;
    const int depth = after ? place - edge : edge - 1 - place;
    const auto tap = [&](const int distance) { return clamped(blocks, int2(position) + step * (after ? distance - depth : depth - distance)); };
    const float4 own = tap(depth);
    const float4 jump = metal::abs(tap(0) - tap(-1));
    const float share = 1.0F - metal::smoothstep(parameters.smoothing, 2.0F * parameters.smoothing + FLT_MIN, metal::max3(jump.r, jump.g, jump.b));
    const auto smoothed = [&] { return fold(Steps<taps>(), float4(0.0F), [&](const uint index, const float4 held) { return held + 0.125F * shares[depth][index] * tap(int(index) - 2); }); };
    const bool between = edge > 0 && edge < int(texture_extent(blocks)[axis]);
    output.write(between && share > 0.0F ? metal::mix(own, smoothed(), share) : own, position);
}
