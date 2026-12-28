#import <Foundation/Foundation.h>
#import <Metal/MTLCommandQueue.h>
#import <Metal/MTLDevice.h>

#include <cstdio>
#include <cstdlib>
#include <format>
#include <memory>
#include <print>
#include <utility>

#include "graphics/denoising/denoising.h"
#include "graphics/denoising/interface_digest.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

template <typename... Args>
auto fail(std::format_string<Args...> message, Args&&... args) -> int {
    std::println(stderr, message, std::forward<Args>(args)...);
    return EXIT_FAILURE;
}

auto open_filter(const denoising_interface& api, id<MTLCommandQueue> queue) -> int {
    std::unique_ptr<denoising_filter, decltype(api.filter_destroy)> filter{nullptr, api.filter_destroy};
    void* error = nullptr;
    const auto opened = api.filter_create(queue, std::out_ptr(filter), &error);
    const NSError* const reason = (__bridge_transfer NSError*)error;
    const bool loaded = opened == scheduling_status_done ? filter != nullptr && reason == nil : opened == scheduling_status_unsupported && filter == nullptr && reason != nil;
    return loaded ? EXIT_SUCCESS
                  : fail("Installed OIDN on {} returned {} {}", queue.device.name.UTF8String, std::to_underlying(opened), reason != nil ? reason.localizedDescription.UTF8String : "without a reason");
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto main() -> int {
    @autoreleasepool {
        const auto status = denoising_interface_verify(denoising_interface_digest);
        const id<MTLCommandQueue> queue = [MTLCreateSystemDefaultDevice() newCommandQueue];
        return status != scheduling_status_done ? fail("Installed library rejected the imported definition {:#x}", denoising_interface_digest)
               : denoising_interface_verify(denoising_interface_digest ^ 1ULL) != scheduling_status_unsupported ? fail("Installed library accepted a definition of other headers")
               : queue == nil                                                                                   ? fail("No Metal command queue")
                                                                                                                : open_filter(*denoising_interface_read(), queue);
    }
}
