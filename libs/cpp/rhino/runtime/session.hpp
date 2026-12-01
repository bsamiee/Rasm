#pragma once

#include <memory>

#include "runtime/runtime.h"

// --- [SERVICES] ------------------------------------------------------------------------

namespace rasm::rhino::display {

struct State;

}

namespace rasm::rhino::events {

class State;

}

namespace rasm::rhino::input {

struct State;

}

namespace rasm::rhino::widgets {

class State;

}

struct RasmRhinoSession {
    ON_UUID product;
    std::shared_ptr<rasm::rhino::widgets::State> widgets;
    std::shared_ptr<rasm::rhino::input::State> input;
    std::shared_ptr<rasm::rhino::events::State> events;
    std::shared_ptr<rasm::rhino::display::State> display;
};
