#pragma once

#import <Metal/Metal.h>

#include <optional>

#include "effects.hpp"
#include "evaluations.hpp"
#include "lenses.hpp"
#include "lettering.hpp"
#include "rhino/interactive/lists.h"

namespace rhino::interactive::scene {

// --- [TYPES] ---------------------------------------------------------------------------

struct Inset_image {
    id<MTLTexture> texture{};
    id<MTLTexture> overlay{};
    id<MTLBuffer> outline{};
    std::optional<double> scale{};
    Inset_annotations annotations{inset_annotations_none};
    bool bottom_up{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto capture_of(const Reader& reader, const rhino_inset& inset, const Candidate& candidate, const Lens& lens, CRhinoDisplayPipeline& pipeline) -> std::optional<Inset_image>;

}
