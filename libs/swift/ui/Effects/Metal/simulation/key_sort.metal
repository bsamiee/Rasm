#include <metal_stdlib>

#include "simulation/packs.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant uint block_stages = 10U;
constexpr constant uint block_length = 1U << block_stages;

// --- [MODELS] --------------------------------------------------------------------------

struct Key_step {
    uint stage;
    uint step;
    uint direction_mask;
    uint reserved;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto spread(const uint index, const uint bit, const uint bits) -> uint { return (index & ((1U << bit) - 1U)) | ((index >> bit) << (bit + bits)); }

static inline auto reverses(const uint index, const uint stage, const uint mask) -> bool { return (index & (2U << stage) & mask) != 0U; }

static inline auto descending(const uint2 first, const uint2 second, const bool reversed) -> metal::array<uint2, 2> {
    const bool exchanged = (as_type<ulong>(uint2(~first.y, first.x)) < as_type<ulong>(uint2(~second.y, second.x))) != reversed;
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
[[kernel]] void exchange(device uint2* const keys [[buffer(0)]], constant Key_step& settings [[buffer(1)]], const uint index [[thread_position_in_grid]]) {
    constexpr metal::make_integer_sequence<uint, 1U << Bits> taps{};
    const uint lowest = settings.step + 1U - Bits;
    const uint first = spread(index, lowest, Bits);
    const auto held = collected([&](const uint at) { return keys[first + (at << lowest)]; }, taps);
    const auto ordered = merged(held, reverses(first, settings.stage, settings.direction_mask));
    each([&](const uint at) { keys[first + (at << lowest)] = ordered[at]; }, taps);
}

template [[host_name("descending_key_exchange_1")]] [[kernel]] decltype(exchange<1U>) exchange<1U>;
template [[host_name("descending_key_exchange_2")]] [[kernel]] decltype(exchange<2U>) exchange<2U>;
template [[host_name("descending_key_exchange_3")]] [[kernel]] decltype(exchange<3U>) exchange<3U>;
template [[host_name("descending_key_exchange_4")]] [[kernel]] decltype(exchange<4U>) exchange<4U>;

[[kernel, required_threads_per_threadgroup(block_length / 2U, 1, 1)]] void descending_key_blocks(device uint2* const keys [[buffer(0)]],
    constant Key_step& settings [[buffer(1)]],
    const uint group [[threadgroup_position_in_grid]],
    const uint lane [[thread_position_in_threadgroup]]) {
    threadgroup uint2 block[block_length];
    const uint first = group * block_length;
    const uint2 pair = 2U * lane + uint2(0U, 1U);
    block[pair.x] = keys[first + pair.x];
    block[pair.y] = keys[first + pair.y];
    const auto order = [&](const uint stage, const uint step) __attribute__((always_inline)) {
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        const uint low = spread(lane, step, 1U);
        const uint high = low | (1U << step);
        const auto ordered = descending(block[low], block[high], reverses(first + low, stage, settings.direction_mask));
        block[low] = ordered[0];
        block[high] = ordered[1];
        return step > 0U ? uint2(stage, step - 1U) : uint2(stage + 1U);
    };
    const auto sorted = [&](const auto& self, const uint2 at) -> uint { return at.y < block_stages ? self(self, order(at.x, at.y)) : at.x; };
    static_cast<void>(sorted(sorted, uint2(settings.stage, settings.step)));
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    keys[first + pair.x] = block[pair.x];
    keys[first + pair.y] = block[pair.y];
}
