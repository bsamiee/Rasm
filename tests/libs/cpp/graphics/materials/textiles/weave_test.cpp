#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>

#include <array>
#include <concepts>
#include <cstddef>
#include <format>
#include <functional>
#include <memory>
#include <ranges>
#include <string>
#include <string_view>

#include "graphics/materials/interface.h"
#include "graphics/materials/interface_digest.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::size_t ends = 400U;
constexpr std::size_t stripe = 50U;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto finished(std::invocable<const material_error**> auto call) -> void {
    const material_error* error{};
    const auto status = call(&error);
    const std::unique_ptr<const material_error, std::constant_wrapper<material_error_destroy>> held{error};
    INFO((held != nullptr ? held->message : ""));
    REQUIRE(status == material_status_done);
}

template <typename Made, auto Destroy>
auto made_by(std::invocable<Made**, const material_error**> auto call) -> std::unique_ptr<Made, std::constant_wrapper<Destroy>> {
    Made* made{};
    finished([&](const material_error** error) { return call(&made, error); });
    return std::unique_ptr<Made, std::constant_wrapper<Destroy>>{made};
}

auto design_of(const material_library& library, std::string_view text) {
    return made_by<material_design, material_design_destroy>(
        [&](material_design** made, const material_error** error) { return material_design_read(&library, text.data(), text.size(), made, error); });
}

auto written(const material_design& design) -> std::string {
    const char* text{};
    finished([&](const material_error** error) { return material_design_weave_read(&design, "formed[0]", &text, error); });
    return text;
}

auto lines(std::size_t count, auto value) -> std::string {
    return std::views::indices(count)
           | std::views::transform([&](std::size_t index) { return std::format("{}={}\n", index + 1U, std::invoke(value, index)); })
           | std::views::join
           | std::ranges::to<std::string>();
}

auto undulating(std::size_t end) -> std::size_t { return (end + (end % 20U) * (end % 20U) / 20U) % 8U + 1U; }

auto undulating_twill() -> std::string {
    const auto sinking = [](std::size_t treadle) static { return std::format("{},{},{},{} ; sinks", treadle + 1U, (treadle + 1U) % 8U + 1U, (treadle + 2U) % 8U + 1U, (treadle + 3U) % 8U + 1U); };
    return std::format(
        "; from another loom\r\n[wif]\r\nVersion=1.1\n\n[Contents]\nweaving=yes\nWARP=1\nWEFT=true\nTIEUP=on\nTHREADING=yes\nTREADLING=yes\nCOLOR PALETTE=yes\nCOLOR TABLE=yes\nWARP COLORS=yes\n"
        "[WARP COLORS]\n{}[THREADING]\n{}[TIEUP]\n{}[TREADLING]\n{}[COLOR PALETTE]\nEntries=2\nRange=0,255\n[COLOR TABLE]\n1=255,255,255\n2=0,0,255\n"
        "[WEAVING]\nShafts=8\nTreadles=8\n[WARP]\nThreads={}\nColor=1\nUnits=Inches\nSpacing=0.05\nThickness=0.04\n[WEFT]\nThreads=8\nColor=1\nUnits=Decipoints\nSpacing=36\nThickness=28.8\n",
        lines(ends, [](std::size_t end) static { return end / stripe % 2U + 1U; }),
        lines(ends, undulating),
        lines(8U, sinking),
        lines(8U, [](std::size_t pick) static { return pick + 1U; }),
        ends);
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("a draft of a weaving file changes in one stripe and leaves as a file that weaves the same cloth", "[materials][textiles]") {
    const auto library = made_by<material_library, material_library_destroy>(
        [](material_library** made, const material_error** error) static { return material_library_open(materials_interface_digest, nullptr, nullptr, 0U, nullptr, made, error); });
    const auto cloth = design_of(*library, undulating_twill());
    constexpr std::array red{1.0, 0.0, 0.0};
    const std::array edits{material_edit{.place = "formed[0].dyes.color_2.color", .value = red.data(), .count = red.size(), .kind = material_edit_kind_lanes}};
    const auto changed = made_by<material_design, material_design_destroy>(
        [&](material_design** made, const material_error** error) { return material_design_edit(cloth.get(), edits.data(), edits.size(), made, error); });
    const auto file = written(*changed);

    CHECK(file.contains("Shafts=8\nTreadles=8\nRising Shed=yes\n"));
    CHECK(file.contains("\n[WARP]\nThreads=400\nColor=1\nUnits=Centimeters\nSpacing=0.127\nThickness=0.1016\n"));
    CHECK(file.contains("\n[WEFT]\nThreads=8\nColor=1\nUnits=Centimeters\nSpacing=0.127\nThickness=0.1016\n"));
    CHECK(file.contains("\n[COLOR TABLE]\n1=999,999,999\n2=999,0,0\n"));
    CHECK(file.contains("\n[TIEUP]\n1=5,6,7,8\n2=1,6,7,8\n"));
    CHECK(file.contains(std::format("\n[THREADING]\n{}", lines(ends, undulating))));
    CHECK(file.contains(std::format("\n[WARP COLORS]\n{}", lines(ends, [](std::size_t end) static { return end / stripe % 2U + 1U; }))));
    CHECK(written(*design_of(*library, file)) == file);
}
