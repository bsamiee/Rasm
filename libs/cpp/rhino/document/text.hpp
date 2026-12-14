#pragma once

#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory_resource>
#include <span>
#include <string_view>
#include <utility>

#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/document/document.h"

namespace rasm::rhino::document {

// --- [MODELS] --------------------------------------------------------------------------

class Text_arena {
public:
    auto text_of(std::wstring_view text) -> rasm_rhino_document_text {
        const std::pmr::polymorphic_allocator<> storage{&units_};
        const std::span points{storage.allocate_object<ON__UINT32>(text.size()), text.size()};
        const std::span units{storage.allocate_object<ON__UINT16>(text.size() * 2U), text.size() * 2U};
        const auto encoded = transcode(ON_ConvertUTF32ToUTF16, transcode(ON_ConvertWideCharToUTF32, text, points), units);
        return {.units = encoded.data(), .count = encoded.size()};
    }

    auto text_of(const ON_wString& text) -> rasm_rhino_document_text { return text_of(std::wstring_view{text.Array(), static_cast<std::size_t>(text.Length())}); }

private:
    std::pmr::monotonic_buffer_resource units_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto wide_of(rasm_rhino_document_text text) -> std::expected<ON_wString, Refusal> {
    return require(std::in_range<int>(text.count), Refusal::invalid).and_then([text] { return elements_of(text.units, text.count); }).transform([](std::span<const std::uint16_t> units) static {
        const auto wide = transcoded<1U>(ON_ConvertUTF16ToWideChar, units);
        return wide.empty() ? ON_wString{} : ON_wString{wide.data(), static_cast<int>(wide.size())};
    });
}

}
