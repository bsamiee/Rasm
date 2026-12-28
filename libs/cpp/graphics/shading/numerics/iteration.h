#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "graphics/shading/dual.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

template <int L>
struct Cell_window {
    metal::vec<int, L> low;
    metal::vec<uint, L> extent;

    static auto between(const metal::vec<int, L> first, const metal::vec<int, L> last, const uint widest) -> Cell_window {
        return {first, metal::vec<uint, L>(metal::clamp(last - first + 1, 0, int(widest)))};
    }

    auto count() const -> uint {
        return unrolled<0, L>(1U, [&](const int axis, const uint held) { return held * extent[axis]; });
    }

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
    struct Walk {
        metal::vec<uint, L> place;
        uint left;
    };

    const Walk ended = unrolled<0, L - 1>(Walk{metal::vec<uint, L>(0U), index}, [&](const int axis, const Walk held) {
        const uint whole = held.left / extent[axis];
        const uint own = held.left - whole * extent[axis];
        return Walk{lanes_of<L, uint>([&](const int lane) { return lane == axis ? own : held.place[lane]; }), whole};
    });
    return metal::vec<int, L>(lanes_of<L, uint>([&](const int lane) { return lane == L - 1 ? ended.left : ended.place[lane]; }));
}

template <int L>
inline auto Cell_window<L>::operator[](const uint index) const -> metal::vec<int, L> {
    return low + cell_at(index, extent);
}

#endif
