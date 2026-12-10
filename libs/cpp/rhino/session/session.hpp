#pragma once

#include <atomic>
#include <memory>

#include "rhino/core/main_thread.hpp"
#include "rhino/core/runtime.h"

// --- [SERVICES] ------------------------------------------------------------------------

namespace rasm::rhino::scene {

struct State;

}

namespace rasm::rhino::events {

class State;

}

namespace rasm::rhino::grips {

class State;

}

namespace rasm::rhino::document {

struct State;

}

namespace rasm::rhino::viewport {

struct State;

}

namespace rasm::rhino::ui {

struct State;

}

namespace rasm::rhino::widgets {

class State;

}

struct rasm_rhino_session : rasm::rhino::Protected_region::Retire_node {
    std::shared_ptr<rasm::rhino::widgets::State> widgets;
    std::shared_ptr<rasm::rhino::grips::State> grips;
    std::unique_ptr<rasm::rhino::document::State> document;
    std::shared_ptr<rasm::rhino::ui::State> ui;
    std::unique_ptr<rasm::rhino::events::State> events;
    std::shared_ptr<rasm::rhino::viewport::State> viewport;
    std::shared_ptr<rasm::rhino::scene::State> scene;
    std::shared_ptr<rasm_rhino_session> self;
    std::atomic<bool> closing{false};
};
