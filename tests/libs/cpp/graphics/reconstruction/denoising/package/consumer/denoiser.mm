#include "graphics/reconstruction/denoising/denoiser.h"

#import <Metal/MTLCommandQueue.h>
#import <Metal/MTLDevice.h>

#include <cstdio>
#include <cstdlib>
#include <format>
#include <memory>
#include <print>
#include <utility>

#include "graphics/reconstruction/denoising/interface_digest.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

template <typename... Args>
auto fail(std::format_string<Args...> message, Args&&... args) -> int {
    std::println(stderr, message, std::forward<Args>(args)...);
    return EXIT_FAILURE;
}

auto open_device(const metal_denoiser_interface& api, id<MTLCommandQueue> queue) -> int {
    std::unique_ptr<metal_denoiser, decltype(api.destroy)> denoiser{nullptr, api.destroy};
    std::unique_ptr<const metal_error, decltype(api.error_destroy)> error{nullptr, api.error_destroy};
    const auto opened = api.create(denoising_interface_digest, (__bridge void*)queue, std::out_ptr(denoiser), std::out_ptr(error));
    const bool loaded = opened == metal_status_done ? denoiser != nullptr && error == nullptr : opened == metal_status_unsupported && denoiser == nullptr && error != nullptr;
    return loaded ? EXIT_SUCCESS : fail("Installed OIDN on {} returned {} {}", queue.device.name.UTF8String, std::to_underlying(opened), api.error_message_read(error.get()));
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto main() -> int {
    @autoreleasepool {
        const auto* api = metal_denoiser_interface_resolve(denoising_interface_digest);
        const id<MTLCommandQueue> queue = [MTLCreateSystemDefaultDevice() newCommandQueue];
        return api == nullptr ? fail("Installed library rejected the imported definition {:#x}", denoising_interface_digest) : queue == nil ? fail("No Metal command queue") : open_device(*api, queue);
    }
}
