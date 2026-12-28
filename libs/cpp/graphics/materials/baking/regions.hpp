#pragma once

#import <Metal/MTLBuffer.h>
#import <Metal/MTLTexture.h>
#include <objc/objc.h>

#include "domain.hpp"
#include "graphics/imaging/relief/regions.h"

#pragma clang assume_nonnull begin

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

struct Region_labels {
    id<MTLTexture> labels;
    id<MTLBuffer> pieces;
    id<MTLBuffer> regions;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto label_regions(Recorder& recorder, id<MTLTexture> values, Region_rule rule) -> Region_labels;

auto number_regions(Recorder& recorder, const Region_labels& groups, const Region_stock& stock = {}, id<MTLTexture> _Nullable cut_from = nil, id<MTLTexture> _Nullable lifts = nil) -> id<MTLTexture>;

auto region_bytes() -> double;

}

#pragma clang assume_nonnull end
