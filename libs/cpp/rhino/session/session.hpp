#pragma once

#include <cstdint>
#include <memory>

#include "rhino/values/callbacks.hpp"

// --- [TYPES] ---------------------------------------------------------------------------

namespace rhino::document {

class Holds;

}

namespace rhino::events {

class Watchers;

}

namespace rhino::render {

class Holds;

}

namespace rhino::viewport {

struct Displays;

}

namespace rhino::interactive {

struct State;

}

namespace rhino::session {

struct Session final : values::Protected_region::Retire_node {
    const std::unique_ptr<rhino::document::Holds> document;
    const std::unique_ptr<rhino::events::Watchers> events;
    const std::unique_ptr<rhino::render::Holds> render;
    const std::shared_ptr<rhino::viewport::Displays> viewport;
    const std::unique_ptr<rhino::interactive::State> interactive;
    const std::uint32_t first_pool;

    Session(const ON_UUID& product, std::uint32_t first);
    ~Session() noexcept;
};

}
