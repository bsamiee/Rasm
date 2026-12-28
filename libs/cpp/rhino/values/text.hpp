#pragma once

#include <algorithm>
#include <array>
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
#include "boundary.hpp"
#include "buffers.h"
#include "errors.h"
#include "errors.hpp"

namespace rhino::values {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto view_of(const ON_wString& text [[clang::lifetimebound]]) -> std::wstring_view { return std::wstring_view{text.Array(), text.UnsignedLength()}; }

template <auto Convert, typename To, typename From, typename Allocate>
auto transcode_text(std::span<const From> input, std::size_t max_output, Allocate allocate) {
    constexpr std::size_t expansion = std::max(sizeof(From), sizeof(To)) / sizeof(To);
    constexpr std::size_t stride = static_cast<std::size_t>(std::numeric_limits<int>::max()) / expansion - 1UZ;
    const auto boundary = [input](std::size_t index) {
        const auto at = std::min(input.size(), index * stride);
        return at > 0UZ && at < input.size() && ON_IsValidUTF16SurrogatePair(static_cast<unsigned int>(input[at - 1UZ]), static_cast<unsigned int>(input[at])) ? at - 1UZ : at;
    };
    const auto chunks = std::views::indices(input.size() / stride + (input.size() % stride != 0UZ)) | std::views::transform([input, boundary](std::size_t index) {
        const auto start = boundary(index);
        return input.subspan(start, boundary(index + 1UZ) - start);
    });
    const auto convert_chunk = [](std::span<const From> chunk, std::span<To> target) static -> std::expected<std::size_t, Rhino_error> {
        constexpr unsigned int malformed_arguments = 1U;
        constexpr unsigned int insufficient_capacity = 2U;
        const auto capacity = static_cast<int>(std::min(target.size(), static_cast<std::size_t>(std::numeric_limits<int>::max())));
        unsigned int status{};
        const From* next{};
        const int produced = std::invoke(Convert,
            0,
            chunk.data(),
            static_cast<int>(chunk.size()),
            target.data(),
            capacity,
            &status,
            ON_UnicodeErrorParameters::MaskErrors.m_error_mask,
            ON_UnicodeErrorParameters::MaskErrors.m_error_code_point,
            &next);
        return require(
            (status & (malformed_arguments | insufficient_capacity)) == 0U && produced >= 0 && (target.empty() || produced <= capacity) && next == std::to_address(chunk.end()), Rhino_error::invalid)
            .transform([produced] { return static_cast<std::size_t>(produced); });
    };
    const auto transcode = [&](std::optional<std::span<To>> target) {
        const auto limit = target ? target->size() : max_output;
        return std::ranges::fold_left(chunks, std::expected<std::size_t, Rhino_error>{0UZ}, [&](auto total, std::span<const From> chunk) {
            return total.and_then([&](std::size_t offset) {
                return convert_chunk(chunk, target ? target->subspan(offset) : std::span<To>{}).and_then([=](std::size_t produced) {
                    return require(produced <= limit - offset, target ? Rhino_error::failed : Rhino_error::out_of_range).transform([=] { return offset + produced; });
                });
            });
        });
    };
    return transcode(std::nullopt).and_then([&](std::size_t total) {
        return std::invoke(allocate, total, [&](std::span<To> buffer) { return transcode(buffer).and_then([total](std::size_t written) { return require(written == total, Rhino_error::failed); }); });
    });
}

class Text_rows {
public:
    auto try_units(std::wstring_view text) [[clang::lifetimebound]] -> std::expected<std::span<const std::uint16_t>, Rhino_error> {
        return unpooled_catch([](rhino_status status) static noexcept { return std::unexpected{outcome_of(status).error()}; },
            [&] {
                const auto stage = [this](std::size_t count, auto write) {
                    codepoints_.resize(count);
                    const std::span buffer{codepoints_};
                    return std::invoke(write, buffer).transform([buffer] -> std::span<const ON__UINT32> { return buffer; });
                };
                const auto output = [this](std::size_t count, auto write) -> std::expected<std::span<const std::uint16_t>, Rhino_error> {
                    const auto fill = [&] {
                        const auto buffer = std::views::counted(std::pmr::polymorphic_allocator<std::uint16_t>{&units_}.allocate(count), static_cast<std::ptrdiff_t>(count));
                        return std::invoke(write, buffer).transform([buffer] -> std::span<const std::uint16_t> { return buffer; });
                    };
                    return count == 0UZ ? std::span{empty_text}.first(0UZ) : fill();
                };
                constexpr auto max_units = static_cast<std::size_t>(std::numeric_limits<std::ptrdiff_t>::max()) / sizeof(std::uint16_t);
                return transcode_text<&ON_ConvertWideCharToUTF32, ON__UINT32>(std::span{text}, codepoints_.max_size(), stage).and_then([&](std::span<const ON__UINT32> codepoints) {
                    return transcode_text<&ON_ConvertUTF32ToUTF16, std::uint16_t>(codepoints, max_units, output);
                });
            });
    }

    auto try_units(const ON_wString& text) [[clang::lifetimebound]] -> std::expected<std::span<const std::uint16_t>, Rhino_error> { return try_units(view_of(text)); }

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
    static constexpr std::array<std::uint16_t, 1> empty_text{};
    std::vector<ON__UINT32> codepoints_{};
    std::pmr::monotonic_buffer_resource units_{};
};

inline auto wide_text(const rhino_text& text) -> std::expected<ON_wString, Rhino_error> {
    return elements_of(text.units, text.count).and_then([](std::span<const std::uint16_t> units) static {
        constexpr auto max_wide = static_cast<std::size_t>(std::numeric_limits<int>::max());
        return transcode_text<&ON_ConvertUTF16ToWideChar, wchar_t>(units, max_wide, [](std::size_t total, auto write) static -> std::expected<ON_wString, Rhino_error> {
            const auto fill = [&] {
                ON_wString wide;
                return present(wide.SetLength(total), Rhino_error::out_of_memory)
                    .and_then([&](wchar_t& first) { return std::invoke(write, std::views::counted(&first, static_cast<std::ptrdiff_t>(total))); })
                    .transform([&wide] { return std::move(wide); });
            };
            return total == 0UZ ? ON_wString{} : fill();
        });
    });
}

inline auto terminated_text(const rhino_text& text) -> std::expected<ON_wString, Rhino_error> {
    return wide_text(text).and_then(
        [](ON_wString decoded) static { return filled(std::move(decoded), Rhino_error::invalid, [](const ON_wString& value) static { return !view_of(value).contains(L'\0'); }); });
}

}
