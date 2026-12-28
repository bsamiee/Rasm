#pragma once

#import <Metal/MTLTexture.h>
#include <objc/objc.h>

#include "domain.hpp"
#include "graphics/imaging/relief/domain.h"
#include "graphics/imaging/relief/erosion.h"

#pragma clang assume_nonnull begin

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

struct Erosion_maps {
    id<MTLTexture> _Nullable ground;
    id<MTLTexture> _Nullable runoff;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto erode(Recorder& recorder, const material_given& given, id<MTLTexture> relief, id<MTLTexture> _Nullable sky, const Relief_erosion& stated) -> Erosion_maps;

auto erosion_bytes(const Domain& domain, const Relief_erosion& stated) -> Held_bytes;

auto transport(Recorder& recorder, id<MTLTexture> relief, id<MTLTexture> taken, const material_wash& wash, const Relief_domain& measured) -> id<MTLTexture>;

}

#pragma clang assume_nonnull end
