#pragma once

#ifdef __METAL_VERSION__
#include "../dual.h"
#include "../primitives.h"
#include <metal_stdlib>

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Value, uint... At>
[[gnu::always_inline]] static inline auto collected(const Value value, metal::integer_sequence<uint, At...>) -> metal::array<decltype(value(0U)), sizeof...(At)> {
    return {{value(At)...}};
}

template <typename Store, uint... At>
[[gnu::always_inline]] static inline auto each(const Store store, metal::integer_sequence<uint, At...>) -> void {
    (store(At), ...);
}

template <int L>
static inline auto cell_at(const uint index, const metal::vec<uint, L> extent) -> metal::vec<int, L> {
    return lanes_of<L, int>([&](const int axis) { return int(axis == 0 ? index % extent[0] : axis == L - 1 ? index / (L > 2 ? extent[0] * extent[1] : extent[0]) : index / extent[0] % extent[1]); });
}

#endif
