#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "callable.h"
#include "graphics/effects/water/caustics.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_NAMED_VIEW("caustics", Caustics);
INSTANTIATE_NAMED_EFFECT("image_caustics", Caustics);
