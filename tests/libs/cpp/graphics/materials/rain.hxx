#pragma once

#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <string_view>

#include "data/parameters/vectors.h"

namespace material {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::string_view pointed_wall = R"({
    "seed": 45,
    "formed": [
        {"stage":"material_fired_clay","base":"weathered_clamp","units":{"size":"size","joint":"joint"}},
        {"stage":"material_pointing","base":"receded_lime","smear":0.4},
        {"stage":"material_weathering","base":"wall_rain","weather":{"storm":{"storms":"years"}}}
    ],
    "fields":{
        "size":{"stage":"field_value","value":[0.215,0.065,0,0],"unit":"meter"},
        "joint":{"stage":"field_value","value":0.01,"unit":"meter"},
        "years":{"stage":"field_value","value":140,"unit":"year"}
    }
})";

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Bake>
auto rain_on_brick(Bake bake) -> void {
    constexpr float width = 0.375F;
    const auto covered = [&](std::uint32_t side) {
        const auto pixels = bake(side, width / static_cast<float>(side));
        auto totals = std::ranges::fold_left(pixels, std::array<double, 4>{}, [](const auto& sum, packed_float4 pixel) static {
            return std::array{sum[0] + double{pixel.x}, sum[1] + double{pixel.y}, sum[2] + double{pixel.z}, sum[3] + double{pixel.w}};
        });
        std::ranges::transform(totals, totals.begin(), [count = static_cast<double>(pixels.size())](double total) { return total / count; });
        const auto [worn, loose, deposit, damp] = totals;
        CAPTURE(side, worn, loose, deposit, damp);
        CHECK(worn > 0.0);
        CHECK(damp > 0.0);
        CHECK(loose > 0.0);
        CHECK(loose <= worn);
        CHECK(deposit < 0.2);
        return deposit;
    };
    const double distant = covered(192U);
    const double near = covered(384U);
    CHECK(std::abs(near - distant) < 0.05);
}

}
