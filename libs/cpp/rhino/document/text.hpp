#pragma once

#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <numeric>
#include <ranges>
#include <string_view>
#include <utility>
#include <vector>

#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/document/document.h"

namespace rasm::rhino::document {

// --- [MODELS] --------------------------------------------------------------------------

class Text_pool {
public:
    struct Slice {
        std::size_t first;
        std::size_t count;
    };

    auto add(std::wstring_view text) -> Slice {
        const auto first = units_.size();
        const bool single_units = std::transform_reduce(text.begin(), text.end(), true, std::bit_and<bool>{}, [](wchar_t code) static {
            const auto point = static_cast<std::uint32_t>(code);
            return point < 0xD800U || (point > 0xDFFFU && point <= 0xFFFFU);
        });
        single_units ? units_.append_range(text | std::views::transform([](wchar_t code) static { return static_cast<std::uint16_t>(code); }))
                     : units_.append_range(transcoded<2U>(ON_ConvertUTF32ToUTF16, transcoded<1U>(ON_ConvertWideCharToUTF32, text)));
        return {.first = first, .count = units_.size() - first};
    }

    auto add(const ON_wString& text) -> Slice { return add(std::wstring_view{text.Array(), static_cast<std::size_t>(text.Length())}); }

    auto text_of(Slice slice) const noexcept [[clang::lifetimebound]] -> rasm_rhino_document_text { return {.units = units_.data() + slice.first, .count = slice.count}; }

private:
    std::vector<std::uint16_t> units_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto wide_of(rasm_rhino_document_text text) -> std::expected<ON_wString, Refusal> {
    return require(std::in_range<int>(text.count), Refusal::invalid).and_then([text] { return elements_of(text.units, text.count); }).transform([](std::span<const std::uint16_t> units) static {
        const auto wide = transcoded<1U>(ON_ConvertUTF16ToWideChar, units);
        return wide.empty() ? ON_wString{} : ON_wString{wide.data(), static_cast<int>(wide.size())};
    });
}

}
