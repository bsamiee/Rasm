#pragma once

#include <cstdint>
#include <memory>

#include "rhino/values/records.h"
#include "rhino/values/retirement.hpp"

// --- [SERVICES] ------------------------------------------------------------------------

namespace rhino::document {

struct State;

}

namespace rhino::events {

class State;

}

namespace rhino::render {

class State;

}

namespace rhino::viewport {

struct State;

}

namespace rhino::interactive {

struct State;

}

struct rasm_rhino_session : rhino::values::Protected_region::Retire_node {
    rasm_rhino_session() noexcept;
    ~rasm_rhino_session() noexcept;

    std::unique_ptr<rhino::document::State> document;
    std::unique_ptr<rhino::events::State> events;
    std::unique_ptr<rhino::render::State> render;
    std::shared_ptr<rhino::viewport::State> viewport;
    std::shared_ptr<rhino::interactive::State> interactive;
    std::uint32_t first_pool{};
};
