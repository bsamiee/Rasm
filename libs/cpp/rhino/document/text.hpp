#pragma once

#include <expected>
#include <span>
#include <utility>
#include <vector>

#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/document/document.h"

namespace rasm::rhino::document {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto text_of(std::span<const std::uint16_t> units) noexcept -> rasm_rhino_document_text { return {.units = units.data(), .count = units.size()}; }

inline auto wide_of(rasm_rhino_document_text text) -> std::expected<ON_wString, Refusal> {
    return all(require(std::in_range<int>(text.count), Refusal::invalid), require(text.count == 0 || text.units != nullptr, Refusal::invalid))
        .and_then([text] { return elements_of(text.units, text.count); })
        .transform([](std::span<const std::uint16_t> units) static {
            const auto wide = transcoded(ON_ConvertUTF32ToWideChar, transcoded(ON_ConvertUTF16ToUTF32, units));
            return wide.empty() ? ON_wString{} : ON_wString{wide.data(), static_cast<int>(wide.size())};
        });
}

}
