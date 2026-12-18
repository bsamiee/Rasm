#pragma once

#include <cstdint>
#include <memory>

#include "rhino/values/callbacks.hpp"
#include "rhino/values/identities.h"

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

// --- [SERVICES] ------------------------------------------------------------------------

struct rhino_session final : rhino::values::Protected_region::Retire_node {
    rhino_session(const ON_UUID& product, std::uint32_t first);
    rhino_session(const rhino_session&) = delete;
    auto operator=(const rhino_session&) -> rhino_session& = delete;
    rhino_session(rhino_session&&) = delete;
    auto operator=(rhino_session&&) -> rhino_session& = delete;
    ~rhino_session() noexcept;

    std::unique_ptr<rhino::document::Holds> document;
    std::unique_ptr<rhino::events::Watchers> events;
    std::unique_ptr<rhino::render::Holds> render;
    std::shared_ptr<rhino::viewport::Displays> viewport;
    std::unique_ptr<rhino::interactive::State> interactive;
    const std::uint32_t first_pool;
};
