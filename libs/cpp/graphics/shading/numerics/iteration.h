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

template <uint Most, int L, typename T, typename Row, typename Step>
[[gnu::always_inline]] static inline auto walked_cells(const metal::vec<int, L> first, const metal::vec<int, L> last, const T initial, const Row row, const Step step) -> T {
    const auto length = [](const int low, const int high) { return low <= high ? uint(high) - uint(low) + 1U : 0U; };
    const uint across = Steps<Most>(length(first[1], last[1])).count;
    const uint deep = Steps<Most>(length(first[L - 1], last[L - 1])).count;
    return fold(Steps<(L > 2 ? Most * Most : Most)>(L > 2 ? across * deep : across), initial, [&](const uint index, const T held) __attribute__((always_inline)) {
        const auto outer = lanes_of<L, int>([&](const int axis) { return axis == 0 ? first[0] : first[axis] + int(axis == 1 ? index % across : index / across); });
        const int2 span = row(outer, int2(first[0], last[0]));
        return fold(Steps<Most>(length(span.x, span.y)), held, [&](const uint along, const T state) __attribute__((always_inline)) {
            return step(state, lanes_of<L, int>([&](const int axis) { return axis == 0 ? span.x + int(along) : outer[axis]; }));
        });
    });
}
#endif
