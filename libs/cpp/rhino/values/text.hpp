#pragma once

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory_resource>
#include <span>
#include <string_view>
#include <utility>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/text.h"

namespace rhino::values {

// --- [MODELS] --------------------------------------------------------------------------

class Text_rows {
public:
    auto view(std::wstring_view text) [[clang::lifetimebound]] -> rasm_rhino_text {
        const auto& [_, mask, replacement] = ON_UnicodeErrorParameters::MaskErrors;
        const std::size_t capacity{text.size() * 2U};
        auto* const units = std::pmr::polymorphic_allocator<>{&units_}.allocate_object<std::uint16_t>(capacity);
        return {
            .units = units,
            .count =
                static_cast<std::size_t>(std::max(ON_ConvertWideCharToUTF16(0, text.data(), static_cast<int>(text.size()), units, static_cast<int>(capacity), nullptr, mask, replacement, nullptr), 0))
        };
    }

private:
    std::pmr::monotonic_buffer_resource units_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto wide_text(const rasm_rhino_text& text) -> std::expected<ON_wString, Rhino_error> {
    return require(std::in_range<int>(text.count), Rhino_error::invalid).and_then([&text] { return elements_of(text.units, text.count); }).transform([](std::span<const std::uint16_t> units) static {
        const auto& [_, mask, replacement] = ON_UnicodeErrorParameters::MaskErrors;
        const auto count = static_cast<int>(units.size());
        ON_wString wide;
        std::ranges::for_each(borrowed(wide.ReserveArray(units.size())),
            [&](wchar_t& first) { wide.SetLength(static_cast<std::size_t>(std::max(ON_ConvertUTF16ToWideChar(0, units.data(), count, &first, count, nullptr, mask, replacement, nullptr), 0))); });
        return wide;
    });
}

}
