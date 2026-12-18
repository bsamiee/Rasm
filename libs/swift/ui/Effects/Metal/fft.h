#pragma once

#include <metal_stdlib>

#include "simulation/packs.h"

#pragma METAL fp math_mode(relaxed)

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant uint fft_sixteenth_turns = 8U;
constexpr constant float2 fft_sixteenth_roots[fft_sixteenth_turns] = {
    float2(1.0F, 0.0F),
    float2(0.92387953F, 0.38268343F),
    float2(M_SQRT1_2_F, M_SQRT1_2_F),
    float2(0.38268343F, 0.92387953F),
    float2(0.0F, 1.0F),
    float2(-0.38268343F, 0.92387953F),
    float2(-M_SQRT1_2_F, M_SQRT1_2_F),
    float2(-0.92387953F, 0.38268343F)
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static constexpr auto fft_lines(const uint size) -> uint { return size >= 512U ? 1U : size < 512U / size ? size : 512U / size; }

static inline auto fft_turned(const float2 phase, const float4 waves) -> float4 { return phase.x * waves + phase.y * float4(-waves.y, waves.x, -waves.w, waves.z); }

static inline auto fft_complex_mul(const float4 first, const float4 second) -> float4 {
    return float4(first.x * second.x - first.y * second.y, first.x * second.y + first.y * second.x, first.z * second.z - first.w * second.w, first.z * second.w + first.w * second.z);
}

template <bool Inverse, typename Wave>
static inline auto fft_synthesized(const Wave wave, metal::integral_constant<uint, 1U>) -> metal::array<float4, 1U> {
    return {{wave(0U)}};
}

template <bool Inverse, typename Wave, uint Count>
static inline auto fft_synthesized(const Wave wave, metal::integral_constant<uint, Count>) -> metal::array<float4, Count> {
    constexpr uint middle = Count / 2U;
    const auto even = fft_synthesized<Inverse>([&](const uint at) { return wave(2U * at); }, metal::integral_constant<uint, middle>{});
    const auto odd = fft_synthesized<Inverse>([&](const uint at) { return wave(2U * at + 1U); }, metal::integral_constant<uint, middle>{});
    const auto joined = [&](const uint at) {
        const uint pair = at % middle;
        const float2 base = fft_sixteenth_roots[pair * (fft_sixteenth_turns / middle)];
        const float2 root = Inverse ? base : float2(base.x, -base.y);
        const float4 phased = fft_turned(root, odd[pair]);
        return at < middle ? even[pair] + phased : even[pair] - phased;
    };
    return collected(joined, metal::make_integer_sequence<uint, Count>{});
}

static inline auto fft_unit_mul(const float2 first, const float2 second) -> float2 {
    return float2(first.x * second.x - first.y * second.y, first.x * second.y + first.y * second.x);
}

static inline auto fft_powers(const float2, metal::integral_constant<uint, 1U>) -> metal::array<float2, 1U> {
    return {{float2(1.0F, 0.0F)}};
}

static inline auto fft_powers(const float2 step, metal::integral_constant<uint, 2U>) -> metal::array<float2, 2U> {
    return {{float2(1.0F, 0.0F), step}};
}

template <uint Count>
static inline auto fft_powers(const float2 step, metal::integral_constant<uint, Count>) -> metal::array<float2, Count> {
    constexpr uint middle = Count / 2U;
    const auto lower = fft_powers(step, metal::integral_constant<uint, middle>{});
    const float2 jump = fft_unit_mul(lower[middle / 2U], lower[middle / 2U]);
    const auto entry = [&](const uint index) { return index < middle ? lower[index] : index == middle ? jump : fft_unit_mul(jump, lower[index - middle]); };
    return collected(entry, metal::make_integer_sequence<uint, Count>{});
}

template <bool Inverse, uint Size, uint Span, uint Radix, typename Load>
static inline auto fft_butterfly(const uint at, const Load load, metal::true_type) -> metal::array<float4, Radix> {
    const auto wave = [&](const uint tap) { return load(at + tap * (Size / Radix)); };
    return fft_synthesized<Inverse>(wave, metal::integral_constant<uint, Radix>{});
}

template <bool Inverse, uint Size, uint Span, uint Radix, typename Load>
static inline auto fft_butterfly(const uint at, const Load load, metal::false_type) -> metal::array<float4, Radix> {
    const float angle = (Inverse ? 2.0F : -2.0F) * float(at % Span) / float(Span * Radix);
    const auto twiddles = fft_powers(float2(metal::fast::cospi(angle), metal::fast::sinpi(angle)), metal::integral_constant<uint, Radix>{});
    const auto wave = [&](const uint tap) {
        const float4 loaded = load(at + tap * (Size / Radix));
        return tap == 0U ? loaded : fft_turned(twiddles[tap], loaded);
    };
    return fft_synthesized<Inverse>(wave, metal::integral_constant<uint, Radix>{});
}

template <bool Inverse, uint Size, uint Span, uint Radix, typename Load, typename Keep>
static inline auto fft_stage(const uint lane, const Load load, const Keep keep) -> void {
    const auto butterfly = [&](const uint turn) {
        return fft_butterfly<Inverse, Size, Span, Radix>(lane + turn * (Size / 16U), load, metal::bool_constant<Span == 1U>{});
    };
    const auto waves = collected(butterfly, metal::make_integer_sequence<uint, 16U / Radix>{});
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const auto spread = [&](const uint index) {
        const uint at = lane + (index / Radix) * (Size / 16U);
        keep((at - at % Span) * Radix + at % Span + (index % Radix) * Span, waves[index / Radix][index % Radix]);
    };
    each(spread, metal::make_integer_sequence<uint, 16U>{});
}

template <bool Inverse, uint Size, uint Span, typename Load, typename Store>
static inline auto fft_line(const uint lane, threadgroup float4* const, const Load load, const Store store, metal::true_type) -> void {
    fft_stage<Inverse, Size, Span, Size / Span>(lane, load, store);
}

template <bool Inverse, uint Size, uint Span, typename Load, typename Store>
static inline auto fft_line(const uint lane, threadgroup float4* const line, const Load load, const Store store, metal::false_type) -> void {
    fft_stage<Inverse, Size, Span, 16U>(lane, load, [&](const uint along, const float4 value) { line[along] = value; });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    fft_line<Inverse, Size, Span * 16U>(lane, line, [&](const uint along) { return line[along]; }, store, metal::bool_constant<(Size / Span <= 256U)>{});
}
