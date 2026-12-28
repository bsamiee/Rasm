#pragma once

#include <algorithm>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <memory_resource>
#include <optional>
#include <ranges>
#include <span>
#include <string_view>
#include <utility>
#include <vector>

#include "arguments.hpp"
#include "buffers.h"
#include "data/outcomes/requirements.hpp"
#include "errors.hpp"

namespace rhino::values {

// --- [TYPES] ---------------------------------------------------------------------------

class Text_rows {
public:
    auto try_units(std::wstring_view text) [[clang::lifetimebound]] -> std::expected<std::span<const std::uint16_t>, Rhino_error>;

    auto try_units(const ON_wString& text) [[clang::lifetimebound]] -> std::expected<std::span<const std::uint16_t>, Rhino_error>;

    auto try_view(const auto& text) [[clang::lifetimebound]] -> std::expected<rhino_text, Rhino_error> {
        return try_units(text).transform([](std::span<const std::uint16_t> held) static noexcept { return rhino_text{.units = held.data(), .count = held.size()}; });
    }

    auto try_view(std::optional<const wchar_t&> text) [[clang::lifetimebound]] -> std::expected<rhino_text, Rhino_error> {
        return try_view(text, [](const wchar_t& first) static { return std::wstring_view{&first}; });
    }

    template <typename Text, std::invocable<const Text&> Project = std::identity>
    auto try_view(const std::optional<Text>& text, Project&& project = {}) [[clang::lifetimebound]] -> std::expected<rhino_text, Rhino_error> {
        return text ? try_view(std::invoke(std::forward<Project>(project), *text)) : std::expected<rhino_text, Rhino_error>{std::in_place};
    }

private:
    std::vector<ON__UINT32> codepoints_{};
    std::pmr::monotonic_buffer_resource units_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto wide_view(const ON_wString& text [[clang::lifetimebound]]) -> std::wstring_view { return std::wstring_view{text.Array(), text.UnsignedLength()}; }

template <auto Convert, typename To, typename From, typename Allocate>
auto transcode_text(std::span<const From> input, Allocate allocate) {
    const auto convert = [input](std::span<To> target) -> std::expected<std::size_t, Rhino_error> {
        constexpr unsigned int malformed_arguments = 1U;
        constexpr unsigned int insufficient_capacity = 2U;
        unsigned int status{};
        const From* next = input.data();
        const int produced = input.empty() ? 0
                                           : std::invoke(Convert,
                                                 0,
                                                 input.data(),
                                                 static_cast<int>(input.size()),
                                                 target.data(),
                                                 static_cast<int>(target.size()),
                                                 &status,
                                                 ON_UnicodeErrorParameters::MaskErrors.m_error_mask,
                                                 ON_UnicodeErrorParameters::MaskErrors.m_error_code_point,
                                                 &next);
        return data::outcomes::require((status & (malformed_arguments | insufficient_capacity)) == 0U && next == std::to_address(input.end()), Rhino_error::invalid).transform([produced] {
            return static_cast<std::size_t>(produced);
        });
    };
    constexpr std::size_t most_per_input = std::max(sizeof(From), sizeof(To)) / sizeof(To);
    return data::outcomes::require(input.size() <= static_cast<std::size_t>(std::numeric_limits<int>::max()) / most_per_input, Rhino_error::out_of_range)
        .and_then([&] { return convert({}); })
        .and_then([&](std::size_t total) { return std::invoke(allocate, total, convert); });
}

inline auto Text_rows::try_units(std::wstring_view text) -> std::expected<std::span<const std::uint16_t>, Rhino_error> {
    const auto stage = [this](std::size_t total, auto write) {
        codepoints_.resize(total);
        const std::span buffer{codepoints_};
        return std::invoke(write, buffer).transform([buffer](std::size_t) -> std::span<const ON__UINT32> { return buffer; });
    };
    const auto output = [this](std::size_t total, auto write) {
        const auto buffer = std::views::counted(std::pmr::polymorphic_allocator<std::uint16_t>{&units_}.allocate(std::max(total, 1UZ)), static_cast<std::ptrdiff_t>(total));
        return std::invoke(write, buffer).transform([buffer](std::size_t) -> std::span<const std::uint16_t> { return buffer; });
    };
    return transcode_text<&ON_ConvertWideCharToUTF32, ON__UINT32>(std::span{text}, stage).and_then([&](std::span<const ON__UINT32> codepoints) {
        return transcode_text<&ON_ConvertUTF32ToUTF16, std::uint16_t>(codepoints, output);
    });
}

inline auto Text_rows::try_units(const ON_wString& text) -> std::expected<std::span<const std::uint16_t>, Rhino_error> { return try_units(wide_view(text)); }

inline auto wide_text(const rhino_text& text) -> std::expected<ON_wString, Rhino_error> {
    return elements_of(text.units, text.count).and_then([](std::span<const std::uint16_t> units) static {
        return transcode_text<&ON_ConvertUTF16ToWideChar, wchar_t>(units, [](std::size_t total, auto write) static -> std::expected<ON_wString, Rhino_error> {
            const auto fill = [&] {
                ON_wString wide;
                return data::outcomes::present(wide.SetLength(total), Rhino_error::out_of_memory)
                    .and_then([&](wchar_t& first) { return std::invoke(write, std::views::counted(&first, static_cast<std::ptrdiff_t>(total))); })
                    .transform([&wide](std::size_t) { return std::move(wide); });
            };
            return total == 0UZ ? ON_wString{} : fill();
        });
    });
}

inline auto terminated_text(const rhino_text& text) -> std::expected<ON_wString, Rhino_error> {
    return wide_text(text).and_then(
        [](ON_wString decoded) static { return data::outcomes::filled(std::move(decoded), Rhino_error::invalid, [](const ON_wString& value) static { return !wide_view(value).contains(L'\0'); }); });
}

inline auto optional_text(const rhino_text& text) -> std::expected<std::optional<ON_wString>, Rhino_error> {
    return data::outcomes::decode_optional(text.units == nullptr ? std::nullopt : std::optional<const rhino_text&>{text}, terminated_text);
}

}
