#pragma once

#import <Metal/Metal.h>

#include <optional>

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/effects.hpp"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/lenses.hpp"
#include "rhino/interactive/scene/lettering.hpp"

namespace rhino::interactive::scene {

// --- [MODELS] --------------------------------------------------------------------------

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
