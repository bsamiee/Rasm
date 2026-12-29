#include <magic_enum/magic_enum.hpp>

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
#include <utility>
#include <vector>

#include "appearance.hxx"
#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/traversal.hxx"
#include "library.hxx"
#include "photograph.hxx"
#include "references.hxx"

using test::appearance::Appearance;
using test::appearance::Reference_library;

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MEASURING]

auto measured_folder(const std::filesystem::path& folder) -> std::expected<Appearance, std::string> {
    @autoreleasepool {
        return test::appearance::photographed(folder).transform([](const test::appearance::Photographed& photograph) static {
            auto found = test::appearance::measured(photograph.windows);
            found.metric = photograph.metric;
            return found;
        });
    }
}

auto remeasure(const std::filesystem::path& file, const std::filesystem::path& root) -> std::expected<void, std::string> {
    return test::appearance::read_references(file)
        .and_then([&](Reference_library references) {
            const auto names = references.pairings
                               | std::views::values
                               | std::views::transform([](const test::appearance::Pairing& pairing) static { return std::array{pairing.look, pairing.shine.value_or(pairing.look)}; })
                               | std::views::join
                               | std::ranges::to<std::set<std::string>>();
            references.surfaces.clear();
            return data::outcomes::fold(names, std::move(references), [&](Reference_library held, const std::string& name) {
                return measured_folder(root / name).transform([&](const Appearance& found) {
                    held.surfaces.emplace(name, found);
                    return std::move(held);
                });
            });
        })
        .and_then([&](const Reference_library& references) { return test::appearance::write_references(file, references); });
}

// --- [PRINTING]

auto print_row(std::string_view name, auto cells) -> void {
    std::print("{:60}", name);
    std::ranges::for_each(cells, [](std::string_view text) static { std::print("{:>13}", text); });
    std::println();
}

auto compare(const std::filesystem::path& file, std::string_view filter, std::span<const std::filesystem::path> beside) -> std::expected<void, std::string> {
    const auto described = [](const test::metal::Compute_error& error) static { return error.detail; };
    return test::appearance::read_references(file).and_then([&](const Reference_library& references) {
        return test::material::Library::open(beside).transform_error(described).transform([&](const test::material::Library& library) {
            const auto cells_of = [&](const std::string& name, const Appearance& made) {
                const auto found = references.reference(name).transform([&](const Appearance& wanted) { return test::appearance::differences(wanted, made); }).value_or([] {
                    test::appearance::Differences absent{};
                    absent.fill(test::appearance::unmeasured);
                    return absent;
                }());
                return std::views::concat(std::array{found.distance()}, found, std::array{made.roughness_from_color, made.height_from_color})
                       | std::views::transform([](float value) static { return std::isfinite(value) ? std::format("{:.2f}", value) : std::string{"-"}; })
                       | std::ranges::to<std::vector>();
            };
            const auto show = [&](const std::string& name) {
                const auto made = library.chain(name).and_then([&](const std::vector<test::material::Node>& chain) { return library.appearance(chain); });
                made ? print_row(name, cells_of(name, *made)) : std::println("{:60}  {}", name, made.error().detail);
            };
            const auto unpaired = library.stages()
                                  | std::views::filter([](const material_stage& stage) static { return stage.surfaces == 1U; })
                                  | std::views::transform([](const material_stage& stage) static {
                                        return data::outcomes::borrowed(stage.presets, stage.preset_count)
                                               | std::views::transform([&](const material_preset& preset) { return std::format("{}/{}", stage.name, preset.name); })
                                               | std::ranges::to<std::vector>();
                                    })
                                  | std::views::join
                                  | std::views::filter([&](const std::string& name) { return !references.pairings.contains(name); })
                                  | std::ranges::to<std::vector>();
            const auto wanted = std::views::filter([filter](const std::string& name) { return name.contains(filter); });
            print_row(
                "", std::views::concat(std::array<std::string_view, 1>{"all"}, magic_enum::enum_names<test::appearance::Measure>(), std::array<std::string_view, 2>{"gloss=color", "height=color"}));
            std::ranges::for_each(references.pairings | std::views::keys | wanted, show);
            std::ranges::for_each(unpaired | wanted, show);
        });
    });
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto main(int count, char** const words) -> int {
    const auto run = [&] {
#pragma clang unsafe_buffer_usage begin
        const std::vector<std::filesystem::path> given(words + 1, words + count);
#pragma clang unsafe_buffer_usage end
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
