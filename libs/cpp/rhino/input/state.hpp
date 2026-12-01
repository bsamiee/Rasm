#pragma once

#include <memory>

#include "rhino/runtime/handles.hpp"

namespace rasm::rhino::input {

// --- [SERVICES] ------------------------------------------------------------------------

class DefinedPickFilter;

struct State {
    Pool<std::shared_ptr<DefinedPickFilter>> pick_filters;
};

}
