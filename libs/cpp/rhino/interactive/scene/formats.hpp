#pragma once

#include <cstdint>
#include <expected>
#include <optional>

#include "rhino/interactive/scene/model.hpp"

namespace rasm::rhino::scene {

// --- [TYPES] ----------------------------------------------------------------------------

enum class Parse_error : std::uint8_t {
    invalid,
    divide_by_zero,
    overflow,
};

// --- [OPERATIONS] -----------------------------------------------------------------------

auto formatting_of(std::optional<const CRhinoDoc&> document) -> ON_SHA1_Hash;

auto format(const List_snapshot& list, const rasm_rhino_format& format, double value, std::optional<const CRhinoDoc&> document) -> ON_wString;

auto parse(const List_snapshot& list, const rasm_rhino_format& format, const ON_wString& text, std::optional<const CRhinoDoc&> document) -> std::expected<double, Parse_error>;

auto typed_value(const rasm_rhino_format& format, double number) -> double;

auto graduation_digits(const rasm_rhino_format& stated, const rasm_rhino_graduation& graduation, ON::OBSOLETE_DistanceDisplayMode mode) -> int;

auto tick_label_of(const List_snapshot& list, const rasm_rhino_graduation& graduation, double value, double index, std::optional<const CRhinoDoc&> document) -> ON_wString;

auto readout_text_of(const Reader& reader, rasm_rhino_range readout, std::optional<const CRhinoDoc&> document) -> ON_wString;

}
