#include <metal_stdlib>

#include "graphics/effects/particles.h"
#include "graphics/shading/instantiation.h"
#include "simulation/packs.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant uint block_length = 1U << shader_key_block_stages;

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto spread(const uint index, const uint bit, const uint bits) -> uint {
    const uint low = (1U << bit) - 1U;
    return (index & low) | ((index & ~low) << bits);
}

static inline auto reverses(const uint index, const uint stage, const uint mask) -> bool { return (((index & mask) >> stage) & 2U) != 0U; }

static inline auto precedes(const uint2 first, const uint2 second) -> bool { return first.x > second.x || (first.x == second.x && first.y < second.y); }

static inline auto descending(const uint2 first, const uint2 second, const bool reversed) -> metal::array<uint2, 2> {
    const bool exchanged = precedes(second, first) != reversed;
    return {{exchanged ? second : first, exchanged ? first : second}};
}

static inline auto merged(const metal::array<uint2, 1> keys, const bool) -> metal::array<uint2, 1> { return keys; }

template <size_t Count>
static inline auto merged(const metal::array<uint2, Count> keys, const bool reversed) -> metal::array<uint2, Count> {
    constexpr uint middle = uint(Count) / 2U;
    const auto parted = [&](const uint side) __attribute__((always_inline)) {
        return merged(collected([&](const uint at) { return descending(keys[at], keys[at + middle], reversed)[side]; }, metal::make_integer_sequence<uint, middle>{}), reversed);
    };
    const auto upper = parted(0U);
    const auto lower = parted(1U);
    return collected([&](const uint at) { return at < middle ? upper[at] : lower[at - middle]; }, metal::make_integer_sequence<uint, uint(Count)>{});
}

// --- [COMPOSITION] ---------------------------------------------------------------------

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
        const auto adjacent = [&] {
            const auto pair = descending(own.xy, own.zw, reversed);
            return uint4(pair[0], pair[1]);
        };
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
            return uint4(ahead == precedes(own.xy, partner.xy) ? own.xy : partner.xy, ahead == precedes(own.zw, partner.zw) ? own.zw : partner.zw);
        };
        return step == 0U ? adjacent() : exchanged();
    };
    const auto sorted = [&](const auto& self, const uint4 own, const uint2 at) -> uint4 {
        const uint4 kept = order(own, at.x, at.y);
        const uint2 next = at.y > 0U ? uint2(at.x, at.y - 1U) : uint2(at.x + 1U);
        return next.y < shader_key_block_stages ? self(self, kept, next) : kept;
    };
    const uint4 ordered = sorted(sorted, uint4(keys[index], keys[index + 1U]), uint2(settings.stage, settings.step));
    keys[index] = ordered.xy;
    keys[index + 1U] = ordered.zw;
}
