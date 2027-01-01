#pragma once

#include "data/parameters/parameter.h"

#ifdef __OBJC__
#import <Metal/MTLHeap.h>
#import <Metal/MTLTexture.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Borrowed placement heap of a mapped sparse texture, or null. Keep the texture alive and include the heap in the residency set of commands that use it")
#ifdef __OBJC__
id<MTLHeap> _Nullable scheduling_placement_heap(id<MTLTexture> texture);
#else
void* _Nullable scheduling_placement_heap(const void* texture);
#endif

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
