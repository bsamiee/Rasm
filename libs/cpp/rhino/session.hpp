#pragma once

#include <memory>
#include <stop_token>

#include "callbacks.hpp"

// --- [TYPES] ---------------------------------------------------------------------------

namespace rhino::document {

class Leases;

}

namespace rhino::events {

class Watchers;

}

namespace rhino::render {

class Display_updates;
class Realtime_modes;

}

namespace rhino::viewport {

struct Displays;

}

namespace rhino::shading {

struct Shadings;

}

namespace rhino::widgets {

struct State;

}

namespace rhino::session {

struct Session final : values::Protected_region::Retire_node {
    std::stop_source closing{};
    const std::unique_ptr<rhino::document::Leases> document;
    const std::unique_ptr<rhino::events::Watchers> events;
    const std::unique_ptr<rhino::render::Display_updates> render;
    const std::unique_ptr<rhino::render::Realtime_modes> realtime;
    const std::shared_ptr<rhino::viewport::Displays> viewport;
    const std::unique_ptr<rhino::shading::Shadings> shading;
    const std::unique_ptr<rhino::widgets::State> widgets;

    explicit Session(const ON_UUID& product);
    ~Session() noexcept;
};

}
