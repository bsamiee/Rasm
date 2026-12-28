#pragma once

#import <Metal/Metal.h>

#include <optional>

#include "rhino/widgets/drawing/effects.hpp"
#include "rhino/widgets/lists.h"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct Candidate;
struct Lens;
class Reader;
struct Capture;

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
