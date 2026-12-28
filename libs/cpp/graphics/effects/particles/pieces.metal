#include <metal_stdlib>

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/sequences.h"
#include "pieces.h"
#include "ribbons.h"
#include "sprites.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Piece_end {
    float2 place;
    bool drawn;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto piece_light(const metal::texture2d<float> picture, const float2 place, const uint2 lattice) -> float4 {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const float2 quarter = 0.25F / float2(lattice);
    const auto tap = [&](const float2 corner) { return picture.sample(linear, place + quarter * corner); };
    return 0.25F * (tap(float2(-1.0F)) + tap(float2(1.0F, -1.0F)) + tap(float2(-1.0F, 1.0F)) + tap(float2(1.0F)));
}

static inline auto piece_place(const uint slot, const uint2 lattice) -> float2 { return (float2(slot % lattice.x, slot / lattice.x) + 0.5F) / float2(lattice); }

static inline auto position_key(const float2 position) -> uint { return 1U + morton_code(uint2(metal::saturate(position) * float(metal::numeric_limits<ushort>::max() >> 1U))); }

static inline auto light_key(const float4 color) -> uint {
    const float light = luminance(color);
    const uint word = as_type<uint>(metal::isfinite(light) ? light : 0.0F);
    const uint ordered = word ^ ((word & 0x80000000U) == 0U ? 0x80000000U : ~0U);
    return metal::max(1U, ordered >> 1U);
}

static inline auto covered_count(const device uint2* const keys, const uint slots) -> uint {
    return partition_point(0U, slots, [&](const uint index) { return keys[index].x != 0U; });
}

static inline auto piece_rank(const uint index, const uint count, const uint total) -> uint { return uint(((ulong(index) * 2UL + 1UL) * count) / (2UL * total)); }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void effect_piece_keys(const metal::texture2d<float> first [[texture(0)]],
    const metal::texture2d<float> second [[texture(1)]],
    device uint2* const keys [[buffer(0)]],
    constant effect_pieces& pieces [[buffer(1)]],
    const uint index [[thread_position_in_grid]]) {
    const bool leads = index < pieces.slots;
    const uint slot = index % pieces.slots;
    const uint2 lattice = leads ? uint2(pieces.across, pieces.down) : uint2(pieces.second_across, pieces.second_down);
    const float4 frame = leads ? float4(pieces.first) : float4(pieces.second);
    const auto key = [&] {
        const float2 place = piece_place(slot, lattice);
        const float4 color = leads ? piece_light(first, place, lattice) : piece_light(second, place, lattice);
        const bool by_position = pieces.pairing == effect_piece_pairing_position;
        return color.a > pieces.least_alpha ? (by_position ? position_key((frame.xy + place * frame.zw) / float2(pieces.extent)) : light_key(color)) : 0U;
    };
    keys[index] = uint2(slot < lattice.x * lattice.y ? key() : 0U, slot);
}

[[kernel]] void effect_piece_count(
    const device uint2* const keys [[buffer(0)]], constant effect_pieces& pieces [[buffer(1)]], constant uint& group [[buffer(2)]], device effect_piece_counts& counts [[buffer(3)]]) {
    const uint2 covered(covered_count(keys, pieces.slots), covered_count(keys + pieces.slots, pieces.slots));
    const uint total = metal::max(covered.x, covered.y);
    counts = {total, covered.x, covered.y, group, {metal::max(1U, total), 1U, 1U, group, 1U, 1U}};
}

[[kernel]] void effect_pieces_place(const metal::texture2d<float> first [[texture(0)]],
    const metal::texture2d<float> second [[texture(1)]],
    device effect_sprite* const sprites [[buffer(0)]],
    constant effect_pieces& stated [[buffer(1)]],
    const device uint2* const keys [[buffer(2)]],
    const device effect_piece_counts& counts [[buffer(3)]],
    const device float4* const points [[buffer(4)]],
    const uint index [[thread_position_in_grid]]) {
    const effect_pieces pieces = stated;
    const uint2 lattice(pieces.across, pieces.down);
    const uint2 other(pieces.second_across, pieces.second_down);
    const bool covered = pieces.pairing == effect_piece_pairing_position || pieces.pairing == effect_piece_pairing_light;
    const auto sorted = [&](const uint offset, const uint count, const uint2 cells) -> Piece_end {
        const uint rank = count != 0U ? piece_rank(index, count, counts.total) : 0U;
        return count != 0U ? Piece_end{piece_place(keys[offset + rank].y, cells), piece_rank(rank, counts.total, count) == index} : Piece_end{float2(-1.0F), false};
    };
    const auto ends = [&]() -> metal::array<Piece_end, 2> {
        switch (pieces.pairing) {
        case effect_piece_pairing_place:
            return {{Piece_end{piece_place(index, lattice), true}, Piece_end{piece_place(index, lattice), true}}};
        case effect_piece_pairing_position:
        case effect_piece_pairing_light:
            return {{sorted(0U, counts.first, lattice), sorted(pieces.slots, counts.second, other)}};
        case effect_piece_pairing_points:
            return {{Piece_end{points[index].xy, points[index].x >= 0.0F}, Piece_end{points[index].zw, points[index].z >= 0.0F}}};
        }
    };
    const auto placed = [&]() -> effect_sprite {
        const auto pair = ends();
        const float4 leaving(pieces.first);
        const float4 arriving(pieces.second);
        const float2 from = pair[0].place;
        const float2 to = pair[1].place;
        const float2 start = from.x >= 0.0F ? leaving.xy + from * leaving.zw : arriving.xy + to * arriving.zw;
        const float2 end = to.x >= 0.0F ? arriving.xy + to * arriving.zw : start;
        const float movement = metal::sinpi(pieces.progress);
        const float along = metal::smoothstep(0.0F, 1.0F, pieces.progress);
        const float2 way = from.x >= 0.0F && to.x >= 0.0F ? metal::mix(from, to, along) : metal::max(from, to);
        const float2 aside = pieces.excursion != 0.0F ? effect_swirls(way, pieces.swirls, pieces.seed) * (pieces.excursion * movement) : float2(0.0F);
        const float4 left = pair[0].drawn ? piece_light(first, from, lattice) : float4(0.0F);
        const float4 reached = pair[1].drawn ? piece_light(second, to, other) : float4(0.0F);
        const float4 ink = metal::mix(left, reached, pieces.progress);
        const float radius = pieces.radius * (1.0F - pieces.shrink * (1.0F - movement));
        effect_sprite sprite{};
        sprite.place = metal::mix(start, end, along) + aside;
        sprite.depth = 1.0F;
        sprite.number = index;
        sprite.axes = float4(radius, 0.0F, 0.0F, radius);
        sprite.softness = pieces.softness;
        sprite.shape = effect_sprite_shape_disc;
        sprite.light = ink.rgb;
        sprite.opacity = pieces.covers != 0U ? ink.a : 0.0F;
        return sprite;
    };
    sprites[index] = !covered || index < counts.total ? placed() : effect_sprite{};
}
