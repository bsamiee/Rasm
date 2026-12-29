#import "associations.h"
#include "pace.h"

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

scheduling_clock* scheduling_clock_of(id<MTL4CommandQueue> queue) {
    NSMutableData* const held = scheduling_associated(queue, @selector(schedulingClock), ^{
        return [NSMutableData dataWithLength:sizeof(scheduling_clock)];
    });
    return (scheduling_clock*)held.mutableBytes;
}

#pragma clang assume_nonnull end
