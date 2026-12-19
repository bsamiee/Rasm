#include "graphics/denoising/denoiser.h"

#import <Metal/MTLCommandQueue.h>
#import <Metal/MTLDevice.h>
#include <OpenImageDenoise/oidn.h>

#include <cstdio>
#include <cstdlib>
#include <format>
#include <memory>
#include <print>
#include <utility>

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

template <typename... Args>
auto fail(std::format_string<Args...> message, Args&&... args) -> int {
    std::println(stderr, message, std::forward<Args>(args)...);
    return EXIT_FAILURE;
}

auto validate(id<MTLCommandQueue> queue) -> int {
    std::unique_ptr<metal_denoiser, std::constant_wrapper<metal_denoiser_destroy>> denoiser;
    std::unique_ptr<const metal_error, std::constant_wrapper<metal_error_destroy>> error;
    const auto opened = metal_denoiser_create(DENOISING_INTERFACE_DIGEST, (__bridge void*)queue, std::out_ptr(denoiser), std::out_ptr(error));
    const bool supported = oidnIsMetalDeviceSupported(queue.device);
    const auto expected = supported ? metal_status_done : metal_status_unsupported;
    const auto digest = metal_denoiser_interface_digest();
    return digest != DENOISING_INTERFACE_DIGEST ? fail("Installed library digest {:#x} differs from the imported definition {:#x}", digest, DENOISING_INTERFACE_DIGEST)
           : opened == expected && bool(denoiser) == supported && bool(error) != supported ? EXIT_SUCCESS
                                                                                           : fail("Installed OIDN on {}: expected {}, got {}{}{}",
                                                                                                 queue.device.name.UTF8String,
                                                                                                 std::to_underlying(expected),
                                                                                                 std::to_underlying(opened),
                                                                                                 error ? ": " : "",
                                                                                                 metal_error_message_read(error.get()));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main() -> int {
    @autoreleasepool {
        const id<MTLCommandQueue> queue = [MTLCreateSystemDefaultDevice() newCommandQueue];
        return queue == nil ? fail("No Metal command queue") : validate(queue);
    }
}
