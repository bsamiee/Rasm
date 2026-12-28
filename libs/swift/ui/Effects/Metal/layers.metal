#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "graphics/effects/layers/body.h"
#include "graphics/effects/layers/finishes.h"
#include "graphics/effects/layers/indirect_light.h"
#include "graphics/effects/layers/ink.h"
#include "graphics/effects/layers/tube.h"
#include "view.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_VIEW(effect_layer_body);
INSTANTIATE_NAMED_VIEW("effect_layer_styles_view", Styled_layer);
INSTANTIATE_VIEW(effect_layer_finish);
INSTANTIATE_VIEW(effect_layer_sweep);
INSTANTIATE_VIEW(effect_layer_tube);
INSTANTIATE_VIEW(effect_layer_bleed);
INSTANTIATE_VIEW(effect_indirect_light);
