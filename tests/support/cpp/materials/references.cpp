#include "references.hxx"

#include <glaze/core/opts.hpp>
#include <glaze/core/reflect.hpp>
#include <glaze/json/read.hpp>
#include <glaze/json/write.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <charconv>
#include <cmath>
#include <cstddef>
#include <expected>
#include <filesystem>
#include <format>
#include <map>
#include <memory>
#include <optional>
#include <ranges>
#include <string>
#include <system_error>
#include <type_traits>
#include <utility>
#include <vector>

#include "appearance.hxx"
#include "data/outcomes/lookup.hxx"

using data::outcomes::find;

namespace test::appearance {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Reference_file {
    std::map<std::string, std::vector<std::string>> pairings;
    std::map<std::string, std::vector<std::optional<float>>> surfaces;
};

constexpr std::size_t statistic_count = sizeof(Appearance) / sizeof(float);

static_assert(std::is_trivially_copyable_v<Appearance> && sizeof(Appearance) % sizeof(float) == 0U);

// --- [OPERATIONS] ----------------------------------------------------------------------

auto statistics_of(const std::vector<std::optional<float>>& row) -> Appearance {
    std::array<float, statistic_count> values{};
    std::ranges::transform(row, values.begin(), [](const std::optional<float>& value) static { return value.value_or(unmeasured); });
    return std::bit_cast<Appearance>(values);
}

auto row_of(const Appearance& surface) -> std::vector<std::optional<float>> {
    const auto rounded = [](float value) static {
        const auto text = std::format("{:.4g}", value);
        float result{};
        const auto read = std::from_chars(std::to_address(text.begin()), std::to_address(text.end()), result);
        return read.ec == std::errc{} && std::isfinite(result) ? std::optional{result} : std::nullopt;
    };
    return std::bit_cast<std::array<float, statistic_count>>(surface) | std::views::transform(rounded) | std::ranges::to<std::vector>();
}

}

auto Reference_library::reference(const std::string& preset) const -> std::optional<Appearance> {
    return find(pairings, preset).and_then([&](const Pairing& pairing) {
        const auto shine = pairing.shine.and_then([&](const std::string& name) { return find(surfaces, name); });
        return find(surfaces, pairing.look).transform([&](const Appearance& look) { return trusted(look, shine); });
    });
}

auto read_references(const std::filesystem::path& file) -> std::expected<Reference_library, std::string> {
    Reference_file held{};
    std::string text;
    const auto failure = glz::read_file_json(held, file.native(), text);
    const auto complete = std::ranges::all_of(held.surfaces | std::views::values, [](const auto& row) static { return row.size() == statistic_count; })
                          && std::ranges::none_of(held.pairings | std::views::values, std::ranges::empty);
    const auto library = [&] {
        return Reference_library{
            .surfaces = held.surfaces | std::views::transform([](const auto& row) static { return std::pair{row.first, statistics_of(row.second)}; }) | std::ranges::to<std::map>(),
            .pairings = held.pairings | std::views::transform([](const auto& row) static {
                const auto& [preset, names] = row;
                return std::pair{preset, Pairing{.look = names.front(), .shine = names.size() > 1U ? std::optional{names[1]} : std::nullopt}};
            }) | std::ranges::to<std::map>()
        };
    };
    return failure    ? std::unexpected{std::format("{} {}", file.string(), glz::format_error(failure, text))}
           : complete ? std::expected<Reference_library, std::string>{library()}
                      : std::unexpected{std::format("{} holds no statistics of this version", file.string())};
}

auto write_references(const std::filesystem::path& file, const Reference_library& references) -> std::expected<void, std::string> {
    const Reference_file held{
        .pairings = references.pairings | std::views::transform([](const auto& row) static {
            const auto& [preset, pairing] = row;
            std::vector names{pairing.look};
            names.append_range(pairing.shine);
            return std::pair{preset, names};
        }) | std::ranges::to<std::map>(),
        .surfaces = references.surfaces | std::views::transform([](const auto& row) static { return std::pair{row.first, row_of(row.second)}; }) | std::ranges::to<std::map>()
    };
    std::string text;
    const auto failure = glz::write_file_json<glz::opts{.prettify = true}>(held, file.native(), text);
    return failure ? std::expected<void, std::string>{std::unexpect, std::format("{} could not be written", file.string())} : std::expected<void, std::string>{};
}

}
