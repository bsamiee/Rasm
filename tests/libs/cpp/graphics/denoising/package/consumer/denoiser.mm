#include "graphics/denoising/denoiser.h"

#import <Metal/MTLCommandQueue.h>
#import <Metal/MTLDevice.h>
#include <OpenImageDenoise/oidn.h>

#include <cstdio>
#include <cstdlib>
#include <format>
#include <iterator>
#include <memory>
#include <print>
#include <string_view>
#include <utility>

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

template <typename... Args>
auto fail(std::format_string<Args...> message, Args&&... args) -> int {
    std::println(stderr, message, std::forward<Args>(args)...);
    return EXIT_FAILURE;
}

auto reject(id<MTLCommandQueue> queue, std::string_view scenario, rasm_metal_denoiser* previous = nullptr) -> int {
    rasm_metal_denoiser* denoiser = previous;
    const rasm_metal_error* error = nullptr;
    const bool missing = scenario == "null_output";
    const auto digest = missing ? RASM_DENOISING_INTERFACE_DIGEST : RASM_DENOISING_INTERFACE_DIGEST ^ 1ULL;
    const auto status = rasm_metal_denoiser_create(digest, (__bridge void*)queue, missing ? nullptr : &denoiser, scenario == "null_error" ? nullptr : &error);
    const bool refused = status == rasm_metal_status_invalid && denoiser == nullptr && (previous == nullptr || error == nullptr);
    const bool returned = denoiser != nullptr;
    rasm_metal_denoiser_destroy(denoiser != previous ? denoiser : nullptr);
    rasm_metal_error_destroy(error);
    return refused
               ? EXIT_SUCCESS
               : fail("{}: expected invalid ({}) and cleared outputs, got {}, denoiser returned: {}", scenario, std::to_underlying(rasm_metal_status_invalid), std::to_underlying(status), returned);
}

auto validate(id<MTLCommandQueue> queue) -> int {
    rasm_metal_denoiser* denoiser = nullptr;
    const rasm_metal_error* error = nullptr;
    const auto opened = rasm_metal_denoiser_create(RASM_DENOISING_INTERFACE_DIGEST, (__bridge void*)queue, &denoiser, &error);
    const std::unique_ptr<rasm_metal_denoiser, decltype(&rasm_metal_denoiser_destroy)> owner{denoiser, rasm_metal_denoiser_destroy};
    const std::unique_ptr<const rasm_metal_error, decltype(&rasm_metal_error_destroy)> reason{error, rasm_metal_error_destroy};
    const bool supported = oidnIsMetalDeviceSupported(queue.device);
    const auto expected = supported ? rasm_metal_status_done : rasm_metal_status_unsupported;
    return opened == expected && bool(owner) == supported && bool(reason) != supported ? reject(queue, "bad_digest", owner.get())
                                                                                       : fail("Installed OIDN on {}: expected {}, got {}{}{}",
                                                                                             queue.device.name.UTF8String,
                                                                                             std::to_underlying(expected),
                                                                                             std::to_underlying(opened),
                                                                                             reason ? ": " : "",
                                                                                             rasm_metal_error_message_read(reason.get()));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main(int argc, char* argv[]) -> int {
    @autoreleasepool {
        const std::string_view scenario = argc == 2 ? *std::next(argv) : "";
        const id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        const id<MTLCommandQueue> queue = [device newCommandQueue];
        return queue == nil                                            ? fail("No Metal command queue")
               : argc == 1                                             ? validate(queue)
               : scenario == "null_error" || scenario == "null_output" ? reject(queue, scenario)
                                                                       : fail("Expected a null_error or null_output case");
    }
}
