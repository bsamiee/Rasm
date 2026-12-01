#pragma once

#include "rhino/runtime/handles.hpp"

namespace rasm::rhino::display {

// --- [SERVICES] ------------------------------------------------------------------------

struct State {
    Pool<CRhinoCacheHandle> caches;
};

}
