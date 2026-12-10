#pragma once

#include <expected>
#include <memory>

#include "rhino/core/handles.hpp"
#include "rhino/core/status.hpp"
#include "rhino/document/document.h"

namespace rasm::rhino::document {

// --- [SERVICES] ------------------------------------------------------------------------

class Defined_pick_filter;

struct State {
    auto register_pick_filter(rasm_rhino_pick_filter_callbacks callbacks) -> std::expected<rasm_rhino_handle, Refusal>;

    auto release(rasm_rhino_handle handle) noexcept -> std::expected<void, Refusal>;

    Pool<std::shared_ptr<Defined_pick_filter>> pick_filters;
};

}
