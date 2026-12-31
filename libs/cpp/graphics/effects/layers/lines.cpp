#include "lines.h"

#include <algorithm>
#include <cstddef>
#include <cstdint>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/vectors.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

extern "C" auto effect_layer_line_tone(const simd_float4* const colors __attribute__((noescape)), std::uint32_t count, float share) noexcept -> simd_float4 {
    const auto ink = data::outcomes::borrowed(colors, count);
    const auto tone = [&] {
        const auto end = ink.size() - 1UZ;
        const float place = std::clamp(share, 0.0F, 1.0F) * static_cast<float>(end);
        const auto low = std::min(static_cast<std::size_t>(place), end);
        const auto first = ink[low];
        const auto last = ink[std::min(low + 1UZ, end)];
        const auto blend = first + (last - first) * (place - static_cast<float>(low));
        const auto gain = blend.w > 0.0F ? 1.0F / blend.w : 0.0F;
        return simd_float4{gain * blend.x, gain * blend.y, gain * blend.z, blend.w};
    };
    return ink.empty() ? simd_float4{} : tone();
}
