#pragma once

#include <expected>
#include <memory>

#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::input {

// --- [SERVICES] ------------------------------------------------------------------------

class DefinedPickFilter;

struct Retirement {
    auto operator()(DefinedPickFilter* filter) const noexcept -> void;
};

struct State {
    auto release(RasmRhinoHandle handle) noexcept -> std::expected<void, Refusal> { return pick_filters.remove(handle); }

    Pool<std::unique_ptr<DefinedPickFilter, Retirement>> pick_filters;
};

}
