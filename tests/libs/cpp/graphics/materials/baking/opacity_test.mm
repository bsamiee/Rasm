#include <algorithm>
#include <array>
#include <cstddef>
#include <ranges>
#include <string_view>

#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include "materials/library.hxx"
#include "metal/compute_harness.hxx"

namespace material {

namespace {

using Catch::Matchers::WithinAbs;
using test::material::Baked;
using test::metal::checked;

// --- [TYPES] ---------------------------------------------------------------------------

struct Light {
    double returned;
    double passed;

    auto over(const Light& below) const -> Light {
        const double between = passed / (1.0 - returned * below.returned);
        return {.returned = returned + passed * between * below.returned, .passed = between * below.passed};
    }
};

struct Mill_sheet {
    std::string_view paper;
    double opacity;
    double tolerance;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto green(const Baked& sheet) -> Light {
    const std::size_t count = std::size_t{sheet.region.width} * sheet.region.height;
    const auto light = std::ranges::fold_left(std::views::indices(count), Light{}, [&](Light sum, std::size_t at) {
        const auto share = double(sheet.at(material_property_subsurface + 3U, at));
        return Light{
            .returned = sum.returned + double(sheet.at(material_property_base + 1U, at)) * (1.0 - share), .passed = sum.passed + double(sheet.at(material_property_subsurface + 1U, at)) * share
        };
    });
    return {.returned = light.returned / double(count), .passed = light.passed / double(count)};
}

auto opacity(const Light& sheet) -> double {
    constexpr std::size_t doublings = 12U;
    const auto stack = std::ranges::fold_left(std::views::indices(doublings), sheet, [](const Light& held, std::size_t) static { return held.over(held); });
    return sheet.returned / stack.returned;
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("one sheet over black returns the share of a thick stack its mill or a conservator measured", "[native][gpu][materials]") {
    constexpr std::array sheets{
        Mill_sheet{.paper = "material_paper/copy", .opacity = 0.94, .tolerance = 0.02},
        Mill_sheet{.paper = "material_paper/newsprint", .opacity = 0.94, .tolerance = 0.02},
        Mill_sheet{.paper = "material_paper/bible", .opacity = 0.761, .tolerance = 0.03},
        Mill_sheet{.paper = "material_paper/tracing", .opacity = 0.325, .tolerance = 0.075},
        Mill_sheet{.paper = "material_paper/gampi", .opacity = 0.2, .tolerance = 0.03}
    };
    const auto library = checked(test::material::Library::open());
    std::ranges::for_each(sheets, [&](const Mill_sheet& sheet) {
        CAPTURE(sheet.paper);
        const auto program = checked(library.program(sheet.paper));
        const auto baked = checked(library.bake(*program, {.texel = 0x1p-9F, .width = 64U, .row_mask = material_stored_rows(material_property_base, material_property_subsurface)}));
        CHECK_THAT(opacity(green(baked)), WithinAbs(sheet.opacity, sheet.tolerance));
    });
}

}
