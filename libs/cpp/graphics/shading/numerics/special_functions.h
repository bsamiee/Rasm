#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [EXPONENTIALS]

template <typename T>
static inline auto exprel(const T x, const T exponential) -> T {
    const T near = 1.0F + x * (0.5F + x * (1.0F / 6.0F + x * (1.0F / 24.0F + x * (1.0F / 120.0F))));
    return metal::select((exponential - 1.0F) / x, near, metal::abs(x) < 0.15F);
}

template <typename T>
static inline auto exprel(const T x) -> T {
    return exprel(x, metal::exp(x));
}

template <typename T>
static inline auto expm1(const T x, const T exponential) -> T {
    return metal::select(exponential - 1.0F, x * exprel(x, exponential), metal::abs(x) < 0.15F);
}

template <typename T>
static inline auto expm1(const T x) -> T {
    return expm1(x, metal::exp(x));
}

#endif
