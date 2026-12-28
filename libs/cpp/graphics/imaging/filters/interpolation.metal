#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/textures.h"

// --- [VALUES] --------------------------------------------------------------------------

namespace {

constexpr constant float reduced_shares[]{1.0334F, 0.6836F, 0.1507F};
constexpr constant float reduced_axis = reduced_shares[0] + 2.0F * (reduced_shares[1] + reduced_shares[2]);
constexpr constant float reduced_whole = reduced_axis * reduced_axis;
constexpr constant float raised_share = 0.027F * reduced_whole;
constexpr constant float kept_shares[]{0.7753F, 0.0312F};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto known(const metal::texture2d<float, metal::access::read> level, const int2 at) -> float4 { return texel(level, at, metal_wrap_mode_code_black, metal_wrap_mode_code_black); }

template <int Reach, typename Share>
inline auto gathered(const Share share) -> float4 {
    constexpr uint side = 2U * uint(Reach) + 1U;
    return fold(Steps<side * side>(), float4(0.0F), [&](const uint tap, const float4 held) { return held + share(int2(uint2(tap % side, tap / side)) - Reach); });
}

inline auto reduced_share(const int2 offset) -> float {
    const int2 away = metal::abs(offset);
    return metal::all(away <= 2) ? reduced_shares[away.x] * reduced_shares[away.y] : 0.0F;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void hole_surround(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> holes [[texture(2)]]) {
    const uint2 position = grid_position();
    const float4 color = source.read(position);
    const float kept = 1.0F - metal::saturate(holes.read(position).a);
    output.write(kept > 0.0F && present(color) ? kept * color : float4(0.0F), position);
}

[[kernel]] void interpolation_reduced(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> finer [[texture(1)]]) {
    const uint2 position = grid_position();
    output.write(gathered<2>([&](const int2 offset) { return reduced_share(offset) * known(finer, 2 * int2(position) + offset); }) / reduced_whole, position);
}

[[kernel]] void interpolation_joined(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> fine [[texture(1)]],
    metal::texture2d<float, metal::access::read> coarse [[texture(2)]]) {
    const uint2 position = grid_position();
    const int2 at = int2(position);
    const auto raised = [&](const int2 offset) {
        const int2 place = at / 2 + offset;
        const float share = reduced_share(at - 2 * place);
        return share > 0.0F ? share * known(coarse, place) : float4(0.0F);
    };
    const auto kept = [&](const int2 offset) { return kept_shares[metal::abs(offset.x)] * kept_shares[metal::abs(offset.y)] * known(fine, at + offset); };
    output.write(raised_share * gathered<1>(raised) + gathered<1>(kept), position);
}

[[kernel]] void holes_filled(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> spread [[texture(2)]],
    metal::texture2d<float, metal::access::read> holes [[texture(3)]]) {
    const uint2 position = grid_position();
    const float4 color = source.read(position);
    const float share = metal::saturate(holes.read(position).a);
    const auto filled = [&] {
        const float4 around = spread.read(position);
        const float4 seen = present(color) ? color : float4(0.0F, 0.0F, 0.0F, 1.0F);
        return around.a > 0.0F ? metal::mix(seen, float4(around.rgb * (seen.a / around.a), seen.a), share) : color;
    };
    output.write(share > 0.0F ? filled() : color, position);
}
