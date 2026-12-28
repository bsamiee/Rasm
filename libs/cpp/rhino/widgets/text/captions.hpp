#pragma once

#include <array>
#include <memory>
#include <optional>

#include "lettering.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/rows.hpp"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct Caption_key {
    ON_wString text;
    std::shared_ptr<const Rows> rows;
    const rhino_style* _Nonnull style;
    std::array<double, 2> measures;

    auto operator==(const Caption_key&) const -> bool = default;
};

struct Caption {
    Caption_key key;
    Run run;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto measured(std::optional<Caption>& held [[clang::lifetimebound]], const Caption_key& caption) -> const Run&;

}
