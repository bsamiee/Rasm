#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "graphics/effects/imaging/camera.h"
#include "graphics/effects/imaging/filters.h"
#include "view.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_VIEW(imaging_defocus_view);
INSTANTIATE_VIEW(imaging_diffraction_view);
INSTANTIATE_VIEW(imaging_path_blur);
