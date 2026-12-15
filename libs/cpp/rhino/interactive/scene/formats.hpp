#pragma once

#include <cstdint>
#include <expected>
#include <functional>
#include <optional>

#include "rhino/interactive/lists/primitives.h"
#include "rhino/interactive/lists/scalars.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/records.h"

namespace rhino::interactive::scene {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Parse_error : std::uint8_t { invalid, divide_by_zero, overflow };

// --- [OPERATIONS] ----------------------------------------------------------------------

auto formatting_of(std::optional<const CRhinoDoc&> document) -> Formatting;

auto scale_of(const rasm_rhino_format& format) -> double;

auto format(const Rows& rows, const rasm_rhino_format& format, double value, std::optional<const CRhinoDoc&> document) -> ON_wString;

auto parse(const Rows& rows, const rasm_rhino_format& format, const ON_wString& text, std::optional<const CRhinoDoc&> document) -> std::expected<double, Parse_error>;

auto graduation_digits(const rasm_rhino_format& stated, const rasm_rhino_graduation& graduation, ON::OBSOLETE_DistanceDisplayMode mode) -> int;

auto tick_writer_of(const Rows& rows [[clang::lifetimebound]], const rasm_rhino_graduation& graduation, std::optional<const CRhinoDoc&> document) -> std::function<ON_wString(const Major&)>;

auto readout_digest_of(const Reader& reader, rasm_rhino_range readout) -> std::uint64_t;

auto readout_text_of(const Reader& reader, rasm_rhino_range readout, std::optional<const CRhinoDoc&> document) -> ON_wString;

}
