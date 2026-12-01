#pragma once

#include <CoreFoundation/CoreFoundation.h>

#include <concepts>

namespace rasm::rhino {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::copy_constructible Work>
    requires std::invocable<const Work&>
auto post(const Work& work) -> void {
    auto* const main = CFRunLoopGetMain();
    CFRunLoopPerformBlock(main, kCFRunLoopCommonModes, ^{
      work();
    });
    CFRunLoopWakeUp(main);
}

}
