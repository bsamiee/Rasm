#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdlib>
#include <expected>
#include <filesystem>
#include <format>
#include <print>
#include <ranges>
#include <set>
#include <span>
#include <string>
#include <string_view>
#include <vector>

#include <magic_enum/magic_enum.hpp>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/traversal.hxx"
#include "metal/compute.hxx"

#include "appearance.hxx"
#include "library.hxx"
#include "photograph.hxx"
#include "references.hxx"

namespace {

using test::appearance::Appearance;
using test::appearance::Reference_library;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto remeasure(const std::filesystem::path& file, const std::filesystem::path& root) -> std::expected<void, std::string> {
    return test::appearance::read_references(file).and_then([&](Reference_library references) {
        const auto pairs = references.pairings | std::views::values;
        const auto names = std::views::concat(pairs | std::views::transform(&test::appearance::Pairing::look), pairs | std::views::transform(&test::appearance::Pairing::shine) | std::views::join)
                           | std::ranges::to<std::set<std::string>>();
        references.surfaces.clear();
        return data::outcomes::each(names, [&](const std::string& name) {
            return test::appearance::photographed(root / name).transform([&](const test::appearance::Photographed& photograph) {
                auto found = test::appearance::measured(photograph.windows);
                found.metric = photograph.metric;
                references.surfaces.emplace(name, found);
            });
        }).and_then([&] { return test::appearance::write_references(file, references); });
    });
}

auto print_row(std::string_view name, auto cells) -> void {
    std::print("{:60}", name);
    std::ranges::for_each(cells, [](std::string_view text) static { std::print("{:>13}", text); });
    std::println();
}

auto compare(const std::filesystem::path& file, std::string_view filter, std::span<const std::filesystem::path> beside) -> std::expected<void, std::string> {
    const auto described = [](const test::metal::Compute_error& error) static { return error.detail; };
    return test::appearance::read_references(file).and_then([&](const Reference_library& references) {
        return test::material::Library::open(beside).transform_error(described).transform([&](const test::material::Library& library) {
            test::appearance::Differences absent{};
            absent.fill(test::appearance::unmeasured);
            const auto show = [&](const std::string& name) {
                const auto made = library.appearance(name);
                const auto print = [&](const Appearance& surface) {
                    const auto found = references.reference(name).transform([&](const Appearance& reference) { return test::appearance::differences(reference, surface); }).value_or(absent);
                    print_row(name,
                        std::views::concat(std::array{found.distance()}, found, std::array{surface.roughness_from_color, surface.height_from_color})
                            | std::views::transform([](float value) static { return std::isfinite(value) ? std::format("{:.2f}", value) : std::string{"-"}; }));
                };
                made ? print(*made) : std::println("{:60}  {}", name, made.error().detail);
            };
            const auto wanted = [filter](const std::string& name) { return name.contains(filter); };
            const auto presets = [](const material_stage& stage) static {
                return data::outcomes::borrowed(stage.presets, stage.preset_count)
                       | std::views::transform([owner = stage.name](const material_preset& preset) { return std::format("{}/{}", owner, preset.name); });
            };
            print_row(
                "", std::views::concat(std::array<std::string_view, 1>{"all"}, magic_enum::enum_names<test::appearance::Measure>(), std::array<std::string_view, 2>{"gloss=color", "height=color"}));
            std::ranges::for_each(references.pairings | std::views::keys | std::views::filter(wanted), show);
            const auto single = std::views::filter([](const material_stage& stage) static { return stage.surfaces == 1U; });
            const auto unpaired = [&](const std::string& name) { return wanted(name) && !references.pairings.contains(name); };
            std::ranges::for_each(library.stages() | single | std::views::transform(presets) | std::views::join | std::views::filter(unpaired), show);
        });
    });
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto main(int count, char** const words) -> int {
    const auto run = [&] {
        const auto given = data::outcomes::borrowed(words, static_cast<std::size_t>(std::max(count, 0))) | std::views::drop(1) | std::ranges::to<std::vector<std::filesystem::path>>();
        const auto outcome = given.size() == 2U && std::filesystem::is_directory(given[1]) ? remeasure(given[0], given[1])
                             : given.size() >= 2U ? compare(given[0], given[1].native(), std::span{given}.subspan(2U))
                                                  : std::unexpected{std::string{"<references.json> <folder of materials> | <references.json> <preset filter> [<metallib>...]"}};
        return outcome.transform_error([](const std::string& cause) static { return test::metal::Compute_error{.kind = test::metal::Compute_failure::command, .detail = std::format("{}\n", cause)}; });
    };
    const auto ended = test::metal::contain(run, "material comparison").transform_error([](const test::metal::Compute_error& error) static {
        test::metal::report(error.detail);
        return EXIT_FAILURE;
    });
    return ended ? EXIT_SUCCESS : ended.error();
}
