#include <metal_stdlib>

#include "graphics/effects/particles.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint block_stages = shader_key_block_stages;
constexpr constant uint block_length = 1U << block_stages;

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto spread(const uint index, const uint bit, const uint bits) -> uint {
    const uint low = (1U << bit) - 1U;
    return (index & low) | ((index & ~low) << bits);
}

static inline auto reverses(const uint index, const uint stage, const uint mask) -> bool { return (((index & mask) >> stage) & 2U) != 0U; }

static inline auto precedes(const uint2 first, const uint2 second) -> bool { return first.x > second.x || (first.x == second.x && first.y < second.y); }

static inline auto selected(const uint2 own, const uint2 other, const bool ahead) -> uint2 { return ahead == precedes(own, other) ? own : other; }

static inline auto merged(const metal::array<uint2, 1> keys, const bool) -> metal::array<uint2, 1> { return keys; }

template <size_t Count>
static inline auto merged(const metal::array<uint2, Count> keys, const bool reversed) -> metal::array<uint2, Count> {
    constexpr uint middle = uint(Count) / 2U;
    const auto parted = [&](const uint side) __attribute__((always_inline)) {
        const bool ahead = (side == 0U) != reversed;
        return merged(collected([&](const uint at) { return selected(keys[at], keys[at + middle], ahead); }, metal::make_integer_sequence<uint, middle>{}), reversed);
    };
    const auto upper = parted(0U);
    const auto lower = parted(1U);
    return collected([&](const uint at) { return at < middle ? upper[at] : lower[at - middle]; }, metal::make_integer_sequence<uint, uint(Count)>{});
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

template <uint Bits>
[[kernel]] void exchange(device uint2* const keys [[buffer(0)]], constant shader_key_step& settings [[buffer(1)]], const uint index [[thread_position_in_grid]]) {
    constexpr metal::make_integer_sequence<uint, 1U << Bits> taps{};
    const uint lowest = settings.step + 1U - Bits;
    const uint first = spread(index, lowest, Bits);
    const auto held = collected([&](const uint at) { return keys[first + (at << lowest)]; }, taps);
    const auto ordered = merged(held, reverses(first, settings.stage, settings.direction_mask));
    each([&](const uint at) { keys[first + (at << lowest)] = ordered[at]; }, taps);
}

INSTANTIATE_KERNEL("descending_key_exchange_1", exchange, 1U);
INSTANTIATE_KERNEL("descending_key_exchange_2", exchange, 2U);
INSTANTIATE_KERNEL("descending_key_exchange_3", exchange, 3U);
INSTANTIATE_KERNEL("descending_key_exchange_4", exchange, 4U);

[[kernel, required_threads_per_threadgroup(block_length / 2U, 1, 1)]] void descending_key_blocks(device uint2* const keys [[buffer(0)]],
    constant shader_key_step& settings [[buffer(1)]],
    const uint group [[threadgroup_position_in_grid]],
    const uint lane [[thread_position_in_threadgroup]],
    const uint width [[threads_per_simdgroup]]) {
    threadgroup uint4 shared[block_length / 2U];
    const uint index = group * block_length + 2U * lane;
    const auto order = [&](const uint4 own, const uint stage, const uint step) __attribute__((always_inline)) {
        const bool reversed = reverses(index, stage, settings.direction_mask);
        const auto exchanged = [&] {
            const uint distance = 1U << (step - 1U);
            const auto across = [&] {
                shared[lane] = own;
                metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
                const uint4 partner = shared[lane ^ distance];
                metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
                return partner;
            };
            const uint4 partner = distance < width ? metal::simd_shuffle_xor(own, ushort(distance)) : across();
            const bool ahead = ((lane & distance) == 0U) != reversed;
            return uint4(selected(own.xy, partner.xy, ahead), selected(own.zw, partner.zw, ahead));
        };
        return step == 0U ? uint4(selected(own.xy, own.zw, !reversed), selected(own.xy, own.zw, reversed)) : exchanged();
    };
    const uint4 ordered = fold(Steps<block_stages>(metal::max(block_stages, settings.stage + 1U) - settings.stage), uint4(keys[index], keys[index + 1U]), [&](const uint later, const uint4 held) {
        const uint stage = settings.stage + later;
        const uint parts = metal::min(later == 0U ? settings.step + 1U : stage + 1U, block_stages);
        return fold(Steps<block_stages>(parts), held, [&](const uint part, const uint4 current) { return order(current, stage, parts - 1U - part); });
    });
    keys[index] = ordered.xy;
    keys[index + 1U] = ordered.zw;
}
