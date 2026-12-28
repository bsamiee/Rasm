#include <metal_stdlib>

#include "codecs.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/pictures.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint cell_side = imaging_codec_limit_cell;
constexpr constant uint block_taps = 8U;
constexpr constant float block_samples = float(block_taps * block_taps);

// --- [TYPES] ---------------------------------------------------------------------------

struct Block_motion {
    float2 vector;
    float confidence;
    float spread;
    uint side;
};

struct Block_contrast {
    float3 light;
    float square;
    float change;
};

struct Block_reading {
    Field_textures textures;
    metal::texture2d<float> under;
    metal::array<float4, 2> found;

    auto extent() const -> float2 { return textures.extent(); }

    auto picture(const uint slot) const -> Texture_picture { return slot != 0U ? textures.picture(slot) : Texture_picture{under}; }

    auto placed(const Field_site at, const field_basis basis) const -> Field_site { return textures.placed(at, basis); }

    auto measured(const imaging_codec_quantity quantity, const float4) const -> Field_sample { return Field_sample(found[uint(quantity)]); }
};

struct Carried_block {
    imaging_codec_block block;
    float apart;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto block_center(const uint2 cell, const uint side) -> float2 { return (float2(cell * cell_side / side) + 0.5F) * float(side); }

template <typename State, typename Step>
[[gnu::always_inline]] static inline auto over_block(const uint2 cell, const uint side, const float reach, const State start, const Step step) -> State {
    const float2 center = block_center(cell, side);
    return fold(Steps<block_taps * block_taps>(), start, [&](const uint tap, const State held) {
        const float2 place = (float2(tap % block_taps, tap / block_taps) + 0.5F) / float(block_taps) - 0.5F;
        return step(center + reach * float(side) * place, held);
    });
}

template <typename Read>
[[gnu::always_inline]] static inline auto block_motion(const uint2 cell, const uint side, const float reach, const Read read) -> Block_motion {
    struct Sums {
        float4 moved;
        float squared;
    };

    const Sums sums = over_block(cell, side, reach, Sums{float4(0.0F), 0.0F}, [&](const float2 at, const Sums held) {
        const shading::Motion found = read(at);
        return Sums{held.moved + found.confidence * float4(found.offset, metal::length_squared(found.offset), 1.0F), held.squared + found.confidence * found.confidence};
    });
    const float2 mean = safe_div(sums.moved.xy, float2(sums.moved.w));
    const float confidence = sums.moved.w / block_samples;
    const float mixed = metal::max(sums.squared / block_samples - confidence * confidence, 0.0F);
    const float varied = metal::max(safe_div(sums.moved.z, sums.moved.w) - metal::length_squared(mean), 0.0F);
    return {mean, confidence, metal::sqrt(varied + mixed * metal::length_squared(mean)), side};
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_codec_blocks(device imaging_codec_block* blocks [[buffer(0)]],
    const device imaging_codec_block* before [[buffer(1)]],
    constant imaging_codec_stream& parameters [[buffer(2)]],
    const device uchar* fields [[buffer(3)]],
    metal::texture2d<float> picture [[texture(0)]],
    metal::texture2d<float> motion [[texture(1)]],
    metal::texture2d<float> drag [[texture(2)]],
    metal::texture2d<float> shown [[texture(3)]],
    metal::texture2d<float> clean [[texture(4)]],
    metal::texture2d_array<float, metal::access::read> older [[texture(5)]]) {
    constexpr uint cells_across = imaging_codec_limit_macroblock / imaging_codec_limit_cell;
    const Field_types<void FIELD_KINDS(FIELD_TYPE_AFTER), imaging_codec_measurement> types{};
    const imaging_codec_stream plain = parameters;
    const uint2 cell = grid_position();
    const uint2 extent = texture_extent(picture);
    const uint columns = imaging_codec_cells(extent.x);
    const bool first = metal::is_null_texture(clean);

    // --- [VECTORS]

    const bool dragged = !metal::is_null_texture(drag);
    const imaging_codec_motion leading = dragged ? plain.drag : plain.motion;
    const auto own = shading::Motion_reader::over(motion, plain.motion.field, float2(extent));
    const auto other = shading::Motion_reader::over(drag, plain.drag.field, float2(extent));
    const float passed = -plain.interval * plain.motion.pace;
    const auto coded = [&](const float2 at) { return own(at, passed); };
    const auto followed = [&](const float2 at) { return dragged ? other(at, -plain.interval * plain.drag.pace) : coded(at); };
    const imaging_codec_partition partition = plain.partition;
    const Block_motion block = fold(
        Steps<3U>(metal::subsat(metal::ctz(partition.largest), metal::ctz(partition.smallest))),
        block_motion(cell, partition.largest, 1.0F, followed),
        [&](const uint, const Block_motion held) { return block_motion(cell, held.side / 2U, 1.0F, followed); },
        [&](const Block_motion held) { return held.spread > partition.spread; });
    const uint side = block.side;
    const uint2 corner = cell * cell_side / side * side / cell_side;
    const auto stood = [&]() -> imaging_codec_block { return before[corner.y * columns + corner.x]; };
    const imaging_codec_block last = before != nullptr ? stood() : imaging_codec_block{};
    const auto guessed = [&] {
        switch (leading.unknown) {
        case imaging_codec_unknown_motion_still:
            return float2(0.0F);
        case imaging_codec_unknown_motion_kept:
            return float2(last.vector);
        case imaging_codec_unknown_motion_neighboring:
            return block_motion(cell, side, 3.0F, followed).vector;
        }
    };
    const auto stepped = [&](const float2 way) { return partition.precision > 0.0F ? metal::rint(partition.precision * way) / partition.precision : way; };
    const bool known = block.confidence >= leading.known && block.confidence > 0.0F;
    const float2 travel = known ? block.vector : guessed();
    const float2 expected = stepped(dragged ? block_motion(cell, side, 1.0F, coded).vector : float2(last.left) + travel);

    // --- [ENCODER]

    const auto texel = [&](const metal::texture2d<float> from, const float2 at) { return from.read(uint2(metal::clamp(int2(metal::floor(at)), 0, int2(extent) - 1))).rgb; };
    const Block_contrast sums = over_block(cell, side, 1.0F, Block_contrast{float3(0.0F), 0.0F, 0.0F}, [&](const float2 at, const Block_contrast held) {
        const float3 now = texel(picture, at);
        const float3 apart = first ? float3(0.0F) : now - texel(clean, at + expected);
        return Block_contrast{held.light + now, held.square + metal::length_squared(now), held.change + metal::length_squared(apart)};
    });
    const float3 light = sums.light / block_samples;
    const float detail = jpeg::white * metal::sqrt(metal::max(sums.square / block_samples - metal::length_squared(light), 0.0F) / 3.0F);
    const float change = jpeg::white * metal::sqrt(sums.change / (3.0F * block_samples));

    // --- [CONTROLS]

    const auto site = [&](const uint width) {
        return Field_site(Surface_location{float3(block_center(cell, width), 0.0F), float3(float(width), 0.0F, 0.0F), float3(0.0F, float(width), 0.0F)}, plain.time);
    };
    const Block_reading read{
        Field_textures::behind(fields, float2(extent)),
        picture,
        {{float4(metal::length(travel), -travel, block.confidence), float4(change, detail, metal::dot(light, luminance_weights()), float(side))}}
    };
    const imaging_codec_stream by_block = fields_followed(fields, types, site(side), read, plain, field_reach_piece);
    const imaging_codec_damage damage = fields_followed(fields, types, site(cell_side), read, by_block, field_reach_texel).damage;

    // --- [CHANNEL]

    const uint seed = seeded(damage.seed);
    const uint2 macroblock = cell / cells_across;
    const uint order = macroblock.y * ((extent.x - 1U) / imaging_codec_limit_macroblock + 1U) + macroblock.x;
    const bool sliced = damage.slice > 1U;
    const float reached = sliced ? float(order % damage.slice + 1U) : 1.0F;
    const int3 alone{int2(corner), int(side)};
    const int3 torn = sliced ? int3(int(order / damage.slice), 0, 0) : alone;
    const auto gathered = [&](const int3 identity, const uint stream) {
        const float4 draws = unit_draws(identity, branch(seed, stream));
        return lanes_of<4, float>(
            [&](const int lane) { return correlated_draw(draws[lane], block_center(cell, side), float2(damage.patch), damage.likeness, float2(0.0F), branch(seed, 8U + 4U * stream + uint(lane))); });
    };
    const float4 losses = sliced ? unit_draws(torn, branch(seed, 0U)) : gathered(torn, 0U);
    const float4 fates = gathered(alone, 1U);
    const float4 ways = unit_draws(torn, branch(seed, 2U));
    const float4 shifts = unit_draws(torn, branch(seed, 3U));
    const auto lost = [&](const float share, const float draw) { return draw < 1.0F - metal::powr(1.0F - metal::saturate(share), reached); };
    const bool cut = first || imaging_codec_since(plain.frame, plain.group) == 0U || own.cut(block_center(cell, side), passed);
    const bool heals = first || fates.x < damage.heals;
    const bool whole = cut || heals || change > detail + plain.tolerance;
    const float2 shares = cut ? damage.pictures : whole ? damage.blocks : damage.corrections;
    const bool holds = !heals && fates.y < damage.holds;
    const bool2 arrives(heals || (!holds && !lost(shares.x, losses.x)), heals || (!holds && !lost(shares.y, losses.x)));

    // --- [DECODER]

    const bool astray = lost(damage.vectors, losses.y);
    const bool repeats = fates.z < damage.repeats;
    const bool fresh = whole && arrives.x;
    const bool renewed = cut && metal::all(arrives);
    const float reach = 1.0F + damage.overshoot;
    const float2 wanted = float2(last.left) + reach * travel;
    const float2 vector = holds ? float2(0.0F) : astray ? stepped(damage.stray * (2.0F * ways.xy - 1.0F)) : repeats ? float2(last.vector) : stepped(wanted);
    const float2 left = holds || astray || repeats ? float2(last.left) : wanted - vector;
    const uint planes = metal::is_null_texture(older) ? 0U : older.get_array_size();
    const uint plane = planes > 0U && fates.w < damage.stale ? 1U + metal::min(uint(ways.z * float(planes)), planes - 1U) : 0U;
    const auto carried = [&] { return over_block(cell, side, 1.0F, float3(0.0F), [&](const float2 at, const float3 held) { return held + texel(shown, at + vector); }) / block_samples; };
    blocks[cell.y * columns + cell.x] = imaging_codec_block{
        renewed ? stepped(known ? reach * block.vector : float2(0.0F)) : vector,
        fresh ? float2(0.0F) : left,
        expected,
        partition.form > 0.0F && !fresh ? carried() : light,
        holds ? float3(0.0F) : damage.drift * (1.0F - float3(arrives.xyy)) * (2.0F * shifts.xyz - 1.0F),
        damage.recovery > 0.0F ? 1.0F - metal::exp(-damage.recovery * plain.interval) : 0.0F,
        ushort(side),
        ushort(plane),
        whole,
        arrives.x,
        arrives.y
    };
}

[[kernel, required_threads_per_threadgroup(jpeg_limit_tile_width, jpeg_limit_tile_height, 1)]] void imaging_codec_prediction(metal::texture2d<float, metal::access::write> shown [[texture(0)]],
    metal::texture2d<float, metal::access::write> clean [[texture(1)]],
    metal::texture2d<float, metal::access::read> picture [[texture(2)]],
    metal::texture2d<float, metal::access::read> shown_before [[texture(3)]],
    metal::texture2d<float, metal::access::read> clean_before [[texture(4)]],
    metal::texture2d_array<float, metal::access::read> older [[texture(5)]],
    const device imaging_codec_block* blocks [[buffer(0)]],
    constant imaging_codec_stream& parameters [[buffer(1)]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint own [[thread_index_in_threadgroup]],
    const uint lane [[thread_index_in_simdgroup]],
    const uint lanes [[threads_per_simdgroup]],
    const uint wave [[simdgroup_index_in_threadgroup]],
    const uint waves [[simdgroups_per_threadgroup]]) {
    threadgroup float4 texels[jpeg::tile_texels];
    threadgroup float samples[jpeg::tile_samples];
    constexpr Texture_filter cubic{metal_sampling_code_cubic, 2, metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp};
    const uint2 position = grid_position();
    const uint2 extent = texture_extent(picture);
    const float2 point = shading::sample_position(position);
    const uint2 cells(imaging_codec_cells(extent.x), imaging_codec_cells(extent.y));
    const auto cell_at = [&](const int2 at) -> const device imaging_codec_block& {
        const uint2 cell = uint2(metal::clamp(at, 0, int2(cells) - 1));
        return blocks[cell.y * cells.x + cell.x];
    };
    const auto block_at = [&](const float2 at) -> imaging_codec_block { return cell_at(int2(metal::floor(at / float(cell_side)))); };
    const imaging_codec_block block = block_at(point);
    const bool first = metal::is_null_texture(clean_before);

    const float4 now = clamped(picture, int2(position));

    // --- [PIECES]

    const float form = parameters.partition.form;
    const auto pieced = [&] {
        const float2 middle = (metal::floor(point / float(block.side)) + 0.5F) * float(block.side);
        const float2 toward = metal::select(float2(-0.5F), float2(0.5F), point >= middle) * float(block.side);
        return unrolled<0, 4>(Carried_block{block, INFINITY}, [&](const int corner, const Carried_block held) {
            const float2 at = metal::clamp(point + toward * float2(corner & 1, corner >> 1), 0.5F, float2(extent) - 0.5F);
            const imaging_codec_block next = block_at(at);
            const float half_side = 0.5F * float(next.side);
            const float2 beyond = metal::max(metal::abs(point - (metal::floor(at / float(next.side)) + 0.5F) * float(next.side)) - half_side, 0.0F) / half_side;
            const float3 seen = next.whole && next.light ? now.rgb : clamped(shown_before, int2(metal::floor(point + float2(next.vector)))).rgb;
            const float apart = metal::mix(metal::max(beyond.x, beyond.y), metal::distance(seen, float3(next.tone)), form);
            return apart < held.apart ? Carried_block{next, apart} : held;
        }).block;
    };
    const imaging_codec_block piece = form > 0.0F && !first ? pieced() : block;

    // --- [ENCODER]

    const float4 expected = first ? float4(0.0F) : sampled(clean_before, point + float2(piece.expected), cubic);
    const float4 base = block.whole ? float4(0.0F) : expected;
    const float3 span = jpeg::white * jpeg::share;
    const float3 codes = span * component_signal(now.rgb - base.rgb);
    const float3 sent = jpeg::recoded(jpeg::Coding(parameters.correction), float4(codes, 0.0F) + jpeg::level, texels, samples, local, own, {lane, lanes}, {wave, waves}).xyz - jpeg::level;
    const float4 made(metal::rint(metal::clamp(component_code((span * component_signal(base.rgb) + sent) / jpeg::share), 0.0F, jpeg::white)) / jpeg::white, now.a);

    // --- [DECODER]

    const float2 source = point + float2(piece.vector);
    const auto referred = [&] { return older.read(uint2(metal::clamp(int2(metal::floor(source)), 0, int2(extent) - 1)), uint(piece.older) - 1U); };
    const float4 old = first ? float4(0.0F) : piece.older > 0U ? referred() : sampled(shown_before, source, cubic);
    const float4 corrected = piece.whole ? made : old + made - expected;
    const float3 signal =
        metal::select(component_signal(old.rgb) + float3(piece.shift) / jpeg::share, component_signal(corrected.rgb), bool3(piece.light, piece.color, piece.color));
    const float4 broken = metal::saturate(float4(component_code(signal), piece.light ? corrected.a : old.a));

    // --- [RECOVERY]

    const float2 place = point / float(cell_side) - 0.5F;
    const int2 corner = int2(metal::floor(place));
    const float2 share = place - float2(corner);
    const auto fading = [&](const int row) { return metal::mix(cell_at(corner + int2(0, row)).fading, cell_at(corner + int2(1, row)).fading, share.x); };
    const float4 result = metal::mix(broken, made, metal::mix(fading(0), fading(1), share.y));
    const bool covered = metal::all(position < extent);
    covered ? shown.write(result, position) : void();
    covered ? clean.write(made, position) : void();
}

[[kernel]] void imaging_codec_smoothing(metal::texture2d<float, metal::access::write> shown [[texture(0)]],
    metal::texture2d<float, metal::access::write> clean [[texture(1)]],
    metal::texture2d<float, metal::access::read> shown_blocks [[texture(2)]],
    metal::texture2d<float, metal::access::read> clean_blocks [[texture(3)]],
    constant imaging_codec_stream& parameters [[buffer(0)]],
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
    const bool between = edge > 0 && edge < int(texture_extent(shown_blocks)[axis]);
    const auto smoothed = [&](const metal::texture2d<float, metal::access::read> blocks) {
        const auto tap = [&](const int distance) { return clamped(blocks, int2(position) + step * (after ? distance - depth : depth - distance)); };
        const float4 own = tap(depth);
        const float4 jump = metal::abs(tap(0) - tap(-1));
        const float share = 1.0F - metal::smoothstep(parameters.smoothing, 2.0F * parameters.smoothing + FLT_MIN, metal::max3(jump.r, jump.g, jump.b));
        const auto mean = [&] { return fold(Steps<taps>(), float4(0.0F), [&](const uint index, const float4 held) { return held + 0.125F * shares[depth][index] * tap(int(index) - 2); }); };
        return between && share > 0.0F ? metal::mix(own, mean(), share) : own;
    };
    shown.write(smoothed(shown_blocks), position);
    clean.write(smoothed(clean_blocks), position);
}

// --- [JPEG]

[[kernel, required_threads_per_threadgroup(jpeg_limit_tile_width, jpeg_limit_tile_height, 1)]] void imaging_jpeg_generation(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant imaging_jpeg_save& save [[buffer(0)]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint own [[thread_index_in_threadgroup]],
    const uint lane [[thread_index_in_simdgroup]],
    const uint lanes [[threads_per_simdgroup]],
    const uint wave [[simdgroup_index_in_threadgroup]],
    const uint waves [[simdgroups_per_threadgroup]]) {
    threadgroup float4 texels[jpeg::tile_texels];
    threadgroup float samples[jpeg::tile_samples];
    const jpeg::Coding coding(save.coding);
    const int2 position = int2(grid_position()) - int2(int(imaging_jpeg_lead(save.left, jpeg_limit_tile_width)), int(imaging_jpeg_lead(save.top, jpeg_limit_tile_height)));
    const float4 shade = unpremultiply(clamped(input, position));
    const float4 codes = jpeg::recoded(coding, shade.a > 0.0F ? coding.encoded(shade.rgb) : float4(NAN), texels, samples, local, own, {lane, lanes}, {wave, waves});
    const float3 color = coding.decoded(metal::clamp(codes, 0.0F, jpeg::white));
    metal::all(position >= 0 && position < int2(texture_extent(output))) ? output.write(float4(color * shade.a, shade.a), uint2(position)) : void();
}
