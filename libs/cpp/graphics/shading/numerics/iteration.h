#pragma once

#ifdef __METAL_VERSION__
#include "../dual.h"
#include "../primitives.h"
#include <metal_stdlib>

// --- [TYPES] ---------------------------------------------------------------------------

template <int L>
struct Cell_window {
    metal::vec<int, L> low;
    metal::vec<uint, L> extent;

    static auto between(const metal::vec<int, L> first, const metal::vec<int, L> last, const uint widest) -> Cell_window {
        return {first, metal::vec<uint, L>(metal::clamp(last - first + 1, 0, int(widest)))};
    }

    auto count() const -> uint { return unrolled<0, L>(1U, [&](const int axis, const uint held) { return held * extent[axis]; }); }

    auto operator[](const uint index) const -> metal::vec<int, L>;
};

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
    const auto stride = [&](const int axis) { return unrolled<0, L>(1U, [&](const int before, const uint held) { return before < axis ? held * extent[before] : held; }); };
    return lanes_of<L, int>([&](const int axis) { return int(index / stride(axis) % extent[axis]); });
}

template <int L>
inline auto Cell_window<L>::operator[](const uint index) const -> metal::vec<int, L> { return low + cell_at(index, extent); }

#endif
