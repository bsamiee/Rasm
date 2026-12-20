#pragma once

#include <cstdint>
#include <expected>
#include <functional>
#include <optional>
#include <vector>

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/identities.h"

namespace rhino::interactive::scene {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Parse_error : std::uint8_t { invalid, divide_by_zero, overflow };

// --- [OPERATIONS] ----------------------------------------------------------------------

auto format_space(unsigned int viewport_serial) -> ON::active_space;

auto formatting_of(std::optional<const CRhinoDoc&> document, ON::active_space space) -> Formatting;

auto scale_of(const rhino_format& format) -> double;

auto format(const Rows& rows, const rhino_format& format, double value, std::optional<const CRhinoDoc&> document, ON::active_space space = ON::model_space) -> ON_wString;

auto parse(const Rows& rows, const rhino_format& format, const ON_wString& text, std::optional<const CRhinoDoc&> document, ON::active_space space = ON::model_space)
    -> std::expected<double, Parse_error>;

auto tick_writer_of(const Rows& rows [[clang::lifetimebound]], const rhino_graduation& graduation, std::optional<const CRhinoDoc&> document, ON::active_space space = ON::model_space)
    -> std::function<ON_wString(const Major&)>;

auto readout_digest_of(const Reader& reader, rhino_range readout) -> std::uint64_t;

auto readout_words_of(const Reader& reader, rhino_range readout, std::uint32_t font, std::optional<const CRhinoDoc&> document, ON::active_space space) -> std::vector<Word>;

}
