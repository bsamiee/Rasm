#pragma once

#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <functional>
#include <ranges>
#include <string_view>

namespace material {

// --- [RAIN] ----------------------------------------------------------------------------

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

template <typename Bake>
auto rain_on_brick(Bake bake) -> void {
    constexpr float width = 0.375F;
    const auto covered = [&](std::uint32_t side) {
        const auto pixels = bake(side, width / static_cast<float>(side));
        const auto mean = [&](auto lane) { return std::ranges::fold_left(pixels | std::views::transform(lane), 0.0, std::plus{}) / static_cast<double>(side * side); };
        const double worn = mean([](const auto pixel) static { return pixel.x; });
        const double loose = mean([](const auto pixel) static { return pixel.y; });
        const double deposit = mean([](const auto pixel) static { return pixel.z; });
        const double damp = mean([](const auto pixel) static { return pixel.w; });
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
