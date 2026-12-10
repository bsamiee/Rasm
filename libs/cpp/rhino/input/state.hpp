#pragma once

#include <expected>
#include <memory>

#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::input {

// --- [SERVICES] ------------------------------------------------------------------------

class Defined_pick_filter;

struct State {
    auto release(rasm_rhino_handle handle) noexcept -> std::expected<void, Refusal>;

    Pool<std::shared_ptr<Defined_pick_filter>> pick_filters;
};

}
