#pragma once

#include "../scripting/handles.hpp"

namespace rasm::rhino::display {

// --- [SERVICES] ------------------------------------------------------------------------

struct State {
    Pool<CDisplayPipelineAttributes> attributes;
    Pool<CRhinoCacheHandle> caches;
};

}
