#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdio>
#include <cstdlib>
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

#include "materials/appearance.hpp"
#include "materials/bakery.hpp"
#include "materials/photograph.hpp"

using test::appearance::Reference_library;

namespace {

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

auto print_sheet(const std::filesystem::path& file, std::string_view filter, std::span<const std::filesystem::path> beside) -> std::expected<void, std::string> {
    const auto described = [](const test::metal::Compute_error& error) static { return error.detail; };
    return test::appearance::read_references(file).and_then([&](const Reference_library& references) {
        return test::material::Bakery::open(beside).transform_error(described).transform([&](const test::material::Bakery& bakery) {
            print_row(
                "", std::views::concat(std::array<std::string_view, 1>{"all"}, magic_enum::enum_names<test::appearance::Measure>(), std::array<std::string_view, 2>{"gloss=color", "height=color"}));
            const auto show = [&](const std::string& name) {
                const auto made = bakery.chain(name).and_then([&](const std::vector<test::material::Formed>& chain) { return bakery.appearance(chain); });
                const auto cells = [&] {
                    const auto reference = references.reference(name);
                    std::array<float, 11> absent{};
                    absent.fill(test::appearance::unmeasured);
                    const auto found = reference.transform([&](const test::appearance::Appearance& wanted) { return test::appearance::differences(wanted, *made); }).value_or(absent);
                    auto all = std::views::concat(std::array{test::appearance::distance(found)}, found, std::array{made->roughness_from_color, made->height_from_color});
                    return std::move(all) | std::views::transform(cell) | std::ranges::to<std::vector>();
                };
                made ? print_row(name, cells()) : std::println("{:60}  {}", name, made.error().detail);
            };
            const auto presets = bakery.stages() | std::views::filter([](const material_stage& stage) static {
                return stage.surfaces == 1U;
            }) | std::views::transform([](const material_stage& stage) static {
                return test::material::viewed(stage.presets, stage.preset_count)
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

auto main(int count, char** const words) -> int {
    const auto run = [&] {
#pragma clang unsafe_buffer_usage begin
        const std::vector<std::filesystem::path> arguments(words + 1, words + count);
#pragma clang unsafe_buffer_usage end
        const auto given = std::span{arguments};
        const auto outcome = given.size() == 2U && std::filesystem::is_directory(given[1]) ? remeasure(given[0], given[1])
                             : given.size() >= 2U ? print_sheet(given[0], given[1].native(), given.subspan(2U))
                                                  : std::unexpected{std::string{"sheet <references.json> <folder of materials> | sheet <references.json> <preset filter> [<metallib>...]"}};
        return outcome.transform_error([](const std::string& cause) static { return test::metal::Compute_error{.kind = test::metal::Compute_failure::command, .detail = std::format("{}\n", cause)}; });
    };
    const auto ended = test::metal::contain(run, "material sheet").transform_error([](const test::metal::Compute_error& error) static {
        test::metal::report(error.detail);
        return EXIT_FAILURE;
    });
    return ended ? EXIT_SUCCESS : ended.error();
}
