#include <metal_stdlib>

#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "ranks.h"
#include "sorting.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Share_search {
    imaging_ranks_turn turn;

    auto counts(const float4 pixel) const -> bool { return pixel.a > 0.0F && present(pixel); }

    auto key(const float4 pixel) const -> uint { return ordered_float(turn.order == imaging_ranks_order_greatest ? metal::max3(pixel.r, pixel.g, pixel.b) : pixel.r); }

    auto first_alike(const device imaging_ranks_found* const found, const uint digits) const -> uint {
        return partition_point(0U, turn.count, [&](const uint at) { return found[at].key < digits; });
    }
};

struct Located {
    uint index;
    uint before;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto float_of(const uint key) -> float {
    constexpr uint sign = 1U << 31U;
    return as_type<float>((key & sign) != 0U ? key ^ sign : 0U - key);
}

template <uint Most, typename Read>
[[gnu::always_inline]] inline auto located(const uint count, const uint wanted, const Read read) -> Located {
    uint2 found(0U);
    static_cast<void>(simd_scan<Most>(count, read, [&](const uint index, const uint through) {
        const uint before = through - read(index);
        found = through > wanted && before <= wanted ? uint2(index, wanted - before) : found;
    }));
    const uint2 shared = metal::simd_max(found);
    return {shared.x, shared.y};
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [RANKS]

[[kernel]] void imaging_ranks_count(device metal::atomic_uint* const counts [[buffer(0)]],
    metal::texture2d<float, metal::access::read> quantities [[texture(0)]],
    const device imaging_ranks_found* const found [[buffer(1)]],
    constant imaging_ranks_turn& turn [[buffer(2)]]) {
    const Share_search ranked{turn};
    const float4 pixel = quantities.read(grid_position());
    const uint digits = ranked.key(pixel) >> turn.shift;
    const uint first = ranked.first_alike(found, digits >> uint(imaging_ranks_digit_bits));
    const bool held = ranked.counts(pixel) && first < turn.count && found[metal::min(first, turn.count - 1U)].key == digits >> uint(imaging_ranks_digit_bits);
    static_cast<void>(histogram_vote(counts, held ? first * uint(imaging_ranks_digits) + digits % uint(imaging_ranks_digits) : 0U, uint(held)));
}

[[kernel]] void imaging_ranks_find(device imaging_ranks_found* const next [[buffer(0)]],
    const device uint* const counts [[buffer(1)]],
    const device imaging_ranks_found* const found [[buffer(2)]],
    constant imaging_ranks_turn& turn [[buffer(3)]],
    constant imaging_ranks_share* const shares [[buffer(4)]],
    const uint index [[threadgroup_position_in_grid]]) {
    const imaging_ranks_found held = found[index];
    const device uint* const row = counts + Share_search{turn}.first_alike(found, held.key) * uint(imaging_ranks_digits);
    const auto tally = [&](const uint digit) { return row[digit]; };
    const bool opens = turn.shift + uint(imaging_ranks_digit_bits) == uint(sizeof(uint) * CHAR_BIT);
    const uint total = opens ? simd_scan<uint(imaging_ranks_digits)>(uint(imaging_ranks_digits), tally, [](const uint, const uint) {}) : held.total;
    const Located digit = located<uint(imaging_ranks_digits)>(uint(imaging_ranks_digits), opens ? nearest_rank(total, shares[index].share) - 1U : held.before, tally);
    const imaging_ranks_found refined{(held.key << uint(imaging_ranks_digit_bits)) | digit.index, digit.before, total};
    metal::simd_is_first() ? static_cast<void>(next[index] = refined) : static_cast<void>(0);
}

[[kernel]] void imaging_ranks_values(metal::texture2d<float, metal::access::write> table [[texture(0)]],
    const device imaging_ranks_found* const found [[buffer(0)]],
    constant imaging_ranks_share* const shares [[buffer(1)]],
    const uint index [[thread_position_in_grid]]) {
    const imaging_ranks_found held = found[index];
    table.write(held.total > 0U ? float4(float3(float_of(held.key)), float(held.total)) : float4(0.0F), uint2(shares[index].column, 0U));
}

[[kernel]] void imaging_ranks_rows(device metal::atomic_uint* const rows [[buffer(0)]],
    metal::texture2d<float, metal::access::read> quantities [[texture(0)]],
    const device imaging_ranks_found* const found [[buffer(1)]],
    constant imaging_ranks_turn& turn [[buffer(2)]]) {
    const Share_search ranked{turn};
    const uint2 position = grid_position();
    const float4 pixel = quantities.read(position);
    const uint first = ranked.first_alike(found, ranked.key(pixel));
    const bool held = ranked.counts(pixel) && first < turn.count && found[metal::min(first, turn.count - 1U)].key == ranked.key(pixel);
    static_cast<void>(histogram_vote(rows, held ? first * quantities.get_height() + position.y : 0U, uint(held)));
}

[[kernel]] void imaging_ranks_colors(metal::texture2d<float, metal::access::write> table [[texture(0)]],
    metal::texture2d<float, metal::access::read> quantities [[texture(1)]],
    const device uint* const rows [[buffer(0)]],
    const device imaging_ranks_found* const found [[buffer(1)]],
    constant imaging_ranks_turn& turn [[buffer(2)]],
    constant imaging_ranks_share* const shares [[buffer(3)]],
    const uint index [[threadgroup_position_in_grid]]) {
    constexpr uint most = uint(grid_longest_side) / least_lanes;
    const Share_search ranked{turn};
    const imaging_ranks_found held = found[index];
    const device uint* const alike = rows + ranked.first_alike(found, held.key) * quantities.get_height();
    const Located row = located<most>(quantities.get_height(), held.before, [&](const uint y) { return alike[y]; });
    const Located column = located<most>(quantities.get_width(), row.before, [&](const uint x) {
        const float4 pixel = quantities.read(uint2(x, row.index));
        return uint(ranked.counts(pixel) && ranked.key(pixel) == held.key);
    });
    const float4 color(quantities.read(uint2(column.index, row.index)).rgb, float(held.total));
    metal::simd_is_first() ? table.write(held.total > 0U ? color : float4(0.0F), uint2(shares[index].column, 0U)) : static_cast<void>(0);
}

// --- [SCORES]

[[kernel]] void imaging_score_keys(device uint2* const pairs [[buffer(0)]], metal::texture2d<float, metal::access::read> picture [[texture(0)]], constant imaging_scored_lane& record [[buffer(1)]]) {
    const uint2 position = grid_position();
    const uint index = position.y * picture.get_width() + position.x;
    pairs[index] = uint2(ordered_float(metal::dot(picture.read(position).rgb, float3(record.weights))), index);
}

[[kernel]] void imaging_score_runs(device uint* const starts [[buffer(0)]], const device uint2* const pairs [[buffer(1)]], const uint index [[thread_position_in_grid]]) {
    starts[index] = uint(index == 0U || pairs[index].x != pairs[metal::max(index, 1U) - 1U].x);
}

[[kernel]] void imaging_score_ranks(device float* const scores [[buffer(0)]],
    const device uint2* const pairs [[buffer(1)]],
    const device uint* const runs [[buffer(2)]],
    const device uint* const firsts [[buffer(3)]],
    constant imaging_scored_lane& record [[buffer(4)]],
    const uint index [[thread_position_in_grid]]) {
    const uint next = runs[index + 1U];
    const uint first = firsts[next - 1U];
    const uint last = next < runs[record.count] ? firsts[next] - 1U : record.count - 1U;
    const uint twice = first + last + 1U;
    const int tail = twice < record.count ? -int(twice) : int(2U * record.count - twice);
    scores[4U * pairs[index].y + record.lane] = normal_quantile_from_tail(float(tail) / (2.0F * float(record.count)));
}

[[kernel]] void imaging_score_picture(metal::texture2d<float, metal::access::write> output [[texture(0)]], const device float4* const scores [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(scores[position.y * output.get_width() + position.x], position);
}
