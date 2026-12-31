#include "client_host.h"

#include <stdint.h>
#include <stdlib.h>

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

// --- [ENTRY_POINTS] --------------------------------------------------------------------

int main(void) {
    @autoreleasepool {
        constexpr uint32_t values[8] = {1U, 2U, 3U, 4U};
        const id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        NS_VALID_UNTIL_END_OF_SCOPE const id<MTL4CommandQueue> queue = [device newMTL4CommandQueue];
        NS_VALID_UNTIL_END_OF_SCOPE const id<MTLBuffer> input = [device newBufferWithBytes:values length:sizeof values options:MTLResourceStorageModeShared];
        NS_VALID_UNTIL_END_OF_SCOPE const id<MTLBuffer> sums = [device newBufferWithBytes:values length:sizeof values options:MTLResourceStorageModeShared];
        return queue == nil ? EXIT_FAILURE : scheduling_client_run((__bridge void*)queue, (__bridge void*)input, (__bridge void*)sums, sums.contents);
    }
}
