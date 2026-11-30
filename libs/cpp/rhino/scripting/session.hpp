#pragma once

#include <rasm/rhino/scripting.h>

#include <memory>

#include "../display/state.hpp"
#include "../events/state.hpp"
#include "../widgets/engines.hpp"
#include "../workspace/state.hpp"

// --- [SERVICES] ------------------------------------------------------------------------

struct RasmRhinoSession {
    ON_UUID product;
    std::shared_ptr<rasm::rhino::widgets::State> widgets = std::make_shared<rasm::rhino::widgets::State>(product);
    std::shared_ptr<rasm::rhino::workspace::State> workspace = std::make_shared<rasm::rhino::workspace::State>();
    std::shared_ptr<rasm::rhino::events::State> events = std::make_shared<rasm::rhino::events::State>(product);
    rasm::rhino::display::State display;
};
