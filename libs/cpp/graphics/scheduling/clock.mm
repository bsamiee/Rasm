#include "clock.hpp"

#import <Foundation/Foundation.h>
#include <objc/runtime.h>

#include <memory>

#include "pace.h"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto clock_of(id<MTL4CommandQueue> queue, std::chrono::steady_clock::time_point (&now)() noexcept) -> Clock {
    const void* const key = sel_registerName(SCHEDULING_CLOCK);
    const auto attached = [&] {
        NSMutableData* const made = [NSMutableData dataWithLength:sizeof(scheduling_clock)];
        objc_setAssociatedObject(queue, key, made, OBJC_ASSOCIATION_RETAIN);
        return made;
    };
    @synchronized(queue) {
        NSMutableData* const found = objc_getAssociatedObject(queue, key);
        NSMutableData* const held = found != nil ? found : attached();
        return Clock{std::shared_ptr<scheduling_clock>{static_cast<scheduling_clock*>(held.mutableBytes), [held](scheduling_clock*) { static_cast<void>(held); }}, now};
    }
}

}

#pragma clang assume_nonnull end
