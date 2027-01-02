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
#include <span>
#include <string_view>
#include <type_traits>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/requirements.hxx"

#include "arguments.hxx"
#include "buffers.h"
#include "errors.hxx"

namespace rhino::values {

// --- [TYPES] ---------------------------------------------------------------------------

class Text_rows {
public:
    auto try_units(std::wstring_view text) [[clang::lifetimebound]] -> std::expected<std::span<const std::uint16_t>, Rhino_error>;

    auto try_units(const ON_wString& text) [[clang::lifetimebound]] -> std::expected<std::span<const std::uint16_t>, Rhino_error>;

    auto try_view(const auto& text) [[clang::lifetimebound]] -> std::expected<rhino_text, Rhino_error>;

    auto try_view(std::optional<const wchar_t&> text) [[clang::lifetimebound]] -> std::expected<rhino_text, Rhino_error>;

    template <typename Text, std::invocable<const Text&> Project = std::identity>
    auto try_view(const std::optional<Text>& text, Project&& project = {}) [[clang::lifetimebound]] -> std::expected<rhino_text, Rhino_error>;

private:
    std::vector<ON__UINT32> codepoints_{};
    std::pmr::monotonic_buffer_resource units_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto wide_view(const ON_wString& text [[clang::lifetimebound]]) -> std::wstring_view { return std::wstring_view{text.Array(), text.UnsignedLength()}; }

template <auto Convert, typename From, std::invocable<std::size_t> Allocate, typename To = std::invoke_result_t<Allocate&, std::size_t>::element_type>
auto transcode_text(std::span<const From> input, Allocate allocate) -> std::expected<std::span<const To>, Rhino_error> {
    const auto convert = [input](std::span<To> target) -> std::expected<std::size_t, Rhino_error> {
        constexpr unsigned int malformed_arguments = 1U;
        constexpr unsigned int insufficient_capacity = 2U;
        auto [status, mask, replacement] = ON_UnicodeErrorParameters::MaskErrors;
        const From* next = input.data();
        const int produced =
            input.empty() ? 0 : std::invoke(Convert, 0, input.data(), static_cast<int>(input.size()), target.data(), static_cast<int>(target.size()), &status, mask, replacement, &next);
        return data::outcomes::require((status & (malformed_arguments | insufficient_capacity)) == 0U && next == std::to_address(input.end()), Rhino_error::invalid).transform([produced] {
            return static_cast<std::size_t>(produced);
        });
    };
    constexpr std::size_t most_per_input = std::max(sizeof(From), sizeof(To)) / sizeof(To);
    return data::outcomes::require(input.size() <= static_cast<std::size_t>(std::numeric_limits<int>::max()) / most_per_input, Rhino_error::out_of_range)
        .and_then([&] { return sizeof(From) == sizeof(To) ? input.size() : convert({}); })
        .and_then([&](std::size_t total) {
            const auto output = std::invoke(allocate, total);
            return output.size() == total ? convert(output).transform([output](std::size_t written) { return output.first(written); }) : std::unexpected{Rhino_error::out_of_memory};
        });
}

inline auto Text_rows::try_units(std::wstring_view text) [[clang::lifetimebound]] -> std::expected<std::span<const std::uint16_t>, Rhino_error> {
    const auto stage = [this](std::size_t capacity) {
        codepoints_.resize(capacity);
        return std::span{codepoints_};
    };
    return transcode_text<&ON_ConvertWideCharToUTF32>(std::span{text}, stage).and_then([this](std::span<const ON__UINT32> codepoints) {
        return transcode_text<&ON_ConvertUTF32ToUTF16>(
            codepoints, [this](std::size_t capacity) { return data::outcomes::borrowed(std::pmr::polymorphic_allocator<std::uint16_t>{&units_}.allocate(std::max(capacity, 1UZ)), capacity); });
    });
}

inline auto Text_rows::try_units(const ON_wString& text) [[clang::lifetimebound]] -> std::expected<std::span<const std::uint16_t>, Rhino_error> { return try_units(wide_view(text)); }

auto Text_rows::try_view(const auto& text) [[clang::lifetimebound]] -> std::expected<rhino_text, Rhino_error> {
    return try_units(text).transform([](std::span<const std::uint16_t> held) static noexcept { return rhino_text{.units = held.data(), .count = held.size()}; });
}

inline auto Text_rows::try_view(std::optional<const wchar_t&> text) [[clang::lifetimebound]] -> std::expected<rhino_text, Rhino_error> {
    return try_view(text, [](const wchar_t& first) static { return std::wstring_view{&first}; });
}

template <typename Text, std::invocable<const Text&> Project>
auto Text_rows::try_view(const std::optional<Text>& text, Project&& project) [[clang::lifetimebound]] -> std::expected<rhino_text, Rhino_error> {
    return text ? try_view(std::invoke(std::forward<Project>(project), *text)) : std::expected<rhino_text, Rhino_error>{std::in_place};
}

inline auto wide_text(const rhino_text& text) -> std::expected<ON_wString, Rhino_error> {
    return elements_of(text.units, text.count).and_then([](std::span<const std::uint16_t> units) static {
        ON_wString wide;
        return transcode_text<&ON_ConvertUTF16ToWideChar>(units, [&wide](std::size_t total) { return data::outcomes::borrowed(wide.SetLength(total), total); }).transform([&wide](auto) {
            return std::move(wide);
        });
    });
}

inline auto terminated_text(const rhino_text& text) -> std::expected<ON_wString, Rhino_error> {
    return wide_text(text).and_then(
        [](ON_wString decoded) static { return data::outcomes::filled(std::move(decoded), Rhino_error::invalid, [](const ON_wString& value) static { return !wide_view(value).contains(L'\0'); }); });
}

inline auto optional_text(const rhino_text& text) -> std::expected<std::optional<ON_wString>, Rhino_error> {
    return data::outcomes::decode_optional(text.units == nullptr && text.count == 0U ? std::nullopt : std::optional<const rhino_text&>{text}, terminated_text);
}

}
