#pragma once

#include <expected>
#include <memory>
#include <string_view>

#include <CoreText/CTLine.h>

#include "rhino/errors.hxx"

class ON_Font;

namespace rhino::document {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto shape_line(const ON_Font& font, std::wstring_view text, double em_size, bool kerning = true, double tracking = 0.0, bool tabular = false)
    -> std::expected<std::shared_ptr<const __CTLine>, values::Rhino_error>;

}
