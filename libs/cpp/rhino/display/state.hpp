#pragma once

#include <memory>

#include "rhino/runtime/handles.hpp"

namespace rasm::rhino::display {

// --- [SERVICES] ------------------------------------------------------------------------

struct State {
    Pool<std::unique_ptr<CDisplayPipelineAttributes>> attributes;
    Pool<CRhinoCacheHandle> caches;
};

}
