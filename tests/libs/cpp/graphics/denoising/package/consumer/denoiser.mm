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
    rasm_metal_denoiser* denoiser = nullptr;
    const rasm_metal_error* error = nullptr;
    const auto opened = rasm_metal_denoiser_create(RASM_DENOISING_INTERFACE_DIGEST, (__bridge void*)queue, &denoiser, &error);
    const std::unique_ptr<rasm_metal_denoiser, decltype(&rasm_metal_denoiser_destroy)> owner{denoiser, rasm_metal_denoiser_destroy};
    const std::unique_ptr<const rasm_metal_error, decltype(&rasm_metal_error_destroy)> reason{error, rasm_metal_error_destroy};
    const bool supported = oidnIsMetalDeviceSupported(queue.device);
    const auto expected = supported ? rasm_metal_status_done : rasm_metal_status_unsupported;
    const auto digest = rasm_metal_denoiser_interface_digest();
    return digest != RASM_DENOISING_INTERFACE_DIGEST ? fail("Installed library digest {:#x} differs from the imported definition {:#x}", digest, RASM_DENOISING_INTERFACE_DIGEST)
           : opened == expected && bool(owner) == supported && bool(reason) != supported ? EXIT_SUCCESS
                                                                                          : fail("Installed OIDN on {}: expected {}, got {}{}{}",
                                                                                                queue.device.name.UTF8String,
                                                                                                std::to_underlying(expected),
                                                                                                std::to_underlying(opened),
                                                                                                reason ? ": " : "",
                                                                                                rasm_metal_error_message_read(reason.get()));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main() -> int {
    @autoreleasepool {
        const id<MTLCommandQueue> queue = [MTLCreateSystemDefaultDevice() newCommandQueue];
        return queue == nil ? fail("No Metal command queue") : validate(queue);
    }
}
