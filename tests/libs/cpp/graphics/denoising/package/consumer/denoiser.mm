#include "graphics/denoising/denoiser.h"

#import <Metal/MTLCommandQueue.h>
#import <Metal/MTLDevice.h>

#include <cstdio>
#include <cstdlib>
#include <format>
#include <memory>
#include <print>
#include <utility>

#include "graphics/denoising/interface_digest.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

template <typename... Args>
auto fail(std::format_string<Args...> message, Args&&... args) -> int {
    std::println(stderr, message, std::forward<Args>(args)...);
    return EXIT_FAILURE;
}

auto open_device(id<MTLCommandQueue> queue) -> int {
    std::unique_ptr<metal_denoiser, std::constant_wrapper<metal_denoiser_destroy>> denoiser;
    std::unique_ptr<const metal_error, std::constant_wrapper<metal_error_destroy>> error;
    const auto opened = metal_denoiser_create(denoising_interface_digest, (__bridge void*)queue, std::out_ptr(denoiser), std::out_ptr(error));
    const auto digest = metal_denoiser_interface_read()->digest;
    const bool loaded = opened == metal_status_done ? denoiser != nullptr && error == nullptr : opened == metal_status_unsupported && denoiser == nullptr && error != nullptr;
    return digest != denoising_interface_digest ? fail("Installed library digest {:#x} differs from the imported definition {:#x}", digest, denoising_interface_digest)
           : loaded                             ? EXIT_SUCCESS
                                                : fail("Installed OIDN on {} returned {} {}", queue.device.name.UTF8String, std::to_underlying(opened), metal_error_message_read(error.get()));
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto main() -> int {
    @autoreleasepool {
        const id<MTLCommandQueue> queue = [MTLCreateSystemDefaultDevice() newCommandQueue];
        return queue == nil ? fail("No Metal command queue") : open_device(queue);
    }
}
