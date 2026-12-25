#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <expected>
#include <filesystem>
#include <format>
#include <print>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "metal/appearance.hpp"
#include "metal/bakery.hpp"
#include "metal/photograph.hpp"

using test::appearance::Reference_library;

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array<std::string_view, std::tuple_size_v<test::appearance::Differences>> measures{
    "color", "gloss", "contrast", "sheen", "edges", "direction", "relief", "form", "agreement", "repetition", "independence"
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto cell(float value) -> std::string { return std::isfinite(value) ? std::format("{:.2f}", value) : std::string{"-"}; }

auto print_row(std::string_view name, auto cells) -> void {
    std::print("{:60}", name);
    std::ranges::for_each(cells, [](std::string_view text) static { std::print("{:>13}", text); });
    std::println();
}

auto measured_folder(const std::filesystem::path& root, const std::string& name) -> std::expected<test::appearance::Appearance, std::string> {
    @autoreleasepool {
        return test::appearance::photographed(root / name).transform([](const test::appearance::Photographed& photograph) static {
            auto found = test::appearance::measured(photograph.windows);
            found.metric = photograph.metric;
            return found;
        });
    }
}

auto remeasure(const std::filesystem::path& file, const std::filesystem::path& root) -> std::expected<void, std::string> {
    return test::appearance::read_references(file)
        .or_else([](const std::string&) static { return std::expected<Reference_library, std::string>{Reference_library{}}; })
        .and_then([&](Reference_library references) {
            auto names = references.pairings
                         | std::views::values
                         | std::views::transform([](const test::appearance::Pairing& pairing) static { return std::array{pairing.look, pairing.shine.value_or(pairing.look)}; })
                         | std::views::join
                         | std::ranges::to<std::vector<std::string>>();
            std::ranges::sort(names);
            const auto repeated = std::ranges::unique(names);
            names.erase(repeated.begin(), repeated.end());
            references.surfaces.clear();
            std::ranges::for_each(names, [&](const std::string& name) {
                const auto found = measured_folder(root, name);
                found ? void(references.surfaces.emplace(name, *found)) : std::println(stderr, "{}", found.error());
            });
            return test::appearance::write_references(file, references);
        });
}

auto print_sheet(const std::filesystem::path& file, std::span<const std::filesystem::path> shaders, std::string_view filter) -> std::expected<void, std::string> {
    const auto described = [](const test::metal::Compute_error& error) static { return error.detail; };
    return test::appearance::read_references(file).and_then([&](const Reference_library& references) {
        return test::material::Bakery::open(shaders).transform_error(described).transform([&](const test::material::Bakery& bakery) {
            print_row("", std::views::concat(std::array<std::string_view, 1>{"all"}, measures, std::array<std::string_view, 2>{"gloss=color", "height=color"}));
            const auto show = [&](const std::string& name) {
                const auto made = bakery.chain(name).and_then([&](const std::vector<test::material::Formed>& chain) { return bakery.appearance(chain); });
                const auto cells = [&] {
                    const auto reference = references.reference(name);
                    test::appearance::Differences found{};
                    found.fill(test::appearance::unmeasured);
                    found = reference ? test::appearance::differences(*reference, *made) : found;
                    auto all = std::views::concat(std::array{test::appearance::distance(found)}, found, std::array{made->roughness_from_color, made->height_from_color});
                    return std::move(all) | std::views::transform(cell) | std::ranges::to<std::vector>();
                };
                made ? print_row(name, cells()) : std::println("{:60}  {}", name, made.error().detail);
            };
            const auto presets = bakery.stages() | std::views::filter([](const material_stage& stage) static {
                return stage.surfaces == 1U;
            }) | std::views::transform([](const material_stage& stage) static {
                return test::material::presets_of(stage)
                       | std::views::transform([&](const material_preset& preset) { return std::format("{}/{}", stage.name, preset.name); })
                       | std::ranges::to<std::vector>();
            }) | std::views::join | std::ranges::to<std::vector>();
            std::ranges::for_each(references.pairings | std::views::keys | std::views::filter([&](const std::string& name) { return name.contains(filter); }), show);
            std::ranges::for_each(presets | std::views::filter([&](const std::string& name) { return name.contains(filter) && !references.pairings.contains(name); }), show);
        });
    });
}

}

// --- [ENTRY_POINT] ---------------------------------------------------------------------

auto main(int count, char** words) -> int {
#pragma clang unsafe_buffer_usage begin
    const std::vector<std::filesystem::path> arguments(words + 1, words + count);
#pragma clang unsafe_buffer_usage end
    const auto given = std::span{arguments};
    const auto outcome = given.size() == 2U && std::filesystem::is_directory(given[1]) ? remeasure(given[0], given[1])
                         : given.size() >= 3U ? print_sheet(given[0], given.subspan(1U, given.size() - 2U), given.back().native())
                                              : std::unexpected{std::string{"sheet <references.json> <folder of materials> | sheet <references.json> <metallib>... <preset filter>"}};
    outcome ? void() : std::println(stderr, "{}", outcome.error());
    return outcome ? 0 : 1;
}
