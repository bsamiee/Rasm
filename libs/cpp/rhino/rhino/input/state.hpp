#pragma once

#include <expected>
#include <memory>

#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::input {

// --- [SERVICES] ------------------------------------------------------------------------

class Defined_pick_filter;

struct Retirement {
    auto operator()(Defined_pick_filter* filter) const noexcept -> void;
};

struct State {
    auto release(rasm_rhino_handle handle) noexcept -> std::expected<void, Refusal> { return pick_filters.remove(handle); }

    Pool<std::unique_ptr<Defined_pick_filter, Retirement>> pick_filters;
};

}
