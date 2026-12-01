#pragma once

#include <memory>

#include "runtime/handles.hpp"

namespace rasm::rhino::display {

// --- [SERVICES] ------------------------------------------------------------------------

struct State {
    Pool<std::unique_ptr<CDisplayPipelineAttributes>> attributes;
    Pool<CRhinoCacheHandle> caches;
};

}
