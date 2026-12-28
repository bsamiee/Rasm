#import <Foundation/Foundation.h>
#import <objc/runtime.h>

#include "timing.h"

#pragma clang assume_nonnull begin

scheduling_clock* scheduling_clock_of(id<MTL4CommandQueue> queue) {
    const SEL key = sel_registerName(SCHEDULING_CLOCK);
    @synchronized(queue) {
        NSMutableData* const found = objc_getAssociatedObject(queue, key);
        NSMutableData* const held = found != nil ? found : [NSMutableData dataWithLength:sizeof(scheduling_clock)];
        objc_setAssociatedObject(queue, key, held, OBJC_ASSOCIATION_RETAIN);
        return (scheduling_clock*)held.mutableBytes;
    }
}

#pragma clang assume_nonnull end
