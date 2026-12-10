#pragma once

#include <atomic>
#include <memory>

#include "rhino/runtime/main_thread.hpp"
#include "rhino/runtime/runtime.h"

// --- [SERVICES] ------------------------------------------------------------------------

namespace rasm::rhino::display {

struct State;

}

namespace rasm::rhino::events {

class State;

}

namespace rasm::rhino::grips {

class State;

}

namespace rasm::rhino::input {

struct State;

}

namespace rasm::rhino::ui {

struct State;

}

namespace rasm::rhino::widgets {

class State;

}

struct rasm_rhino_session {
    std::shared_ptr<rasm::rhino::widgets::State> widgets;
    std::shared_ptr<rasm::rhino::grips::State> grips;
    std::unique_ptr<rasm::rhino::input::State> input;
    std::shared_ptr<rasm::rhino::ui::State> ui;
    std::unique_ptr<rasm::rhino::events::State> events;
    std::shared_ptr<rasm::rhino::display::State> display;
    std::shared_ptr<rasm_rhino_session> self;
    rasm::rhino::Protected_region::Retire_holder<rasm_rhino_session> retire_node{};
    std::atomic<bool> closing{false};

    auto retire_slot() noexcept -> rasm::rhino::Protected_region::Retire_holder<rasm_rhino_session>& { return retire_node; }
};
