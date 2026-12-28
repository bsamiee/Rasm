#pragma once

#include "view.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Effect, typename... At>
[[gnu::always_inline]] static inline auto drawn(const thread Effect& effect, const At... at) -> decltype(effect(at...)) {
    return effect(at...);
}
