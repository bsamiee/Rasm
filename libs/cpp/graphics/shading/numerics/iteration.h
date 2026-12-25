#pragma once

#ifdef __METAL_VERSION__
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
#endif
