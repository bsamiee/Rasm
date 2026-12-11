#import <Metal/MTLCommandQueue.h>
#import <Metal/MTLDevice.h>

#include <cstdio>
#include <cstdlib>

#include "graphics/denoising/denoiser.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main() -> int {
    @autoreleasepool {
        const id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        const id<MTLCommandQueue> queue = [device newCommandQueue];
        if (queue == nil) {
            std::fputs("No Metal command queue for null-output consumer\n", stderr);
            return EXIT_FAILURE;
        }

        rasm_metal_denoiser** denoiser = nullptr;
        rasm_metal_error* error = nullptr;
        const auto status = rasm_metal_denoiser_create(RASM_DENOISING_INTERFACE_DIGEST, (__bridge void*)queue, denoiser, &error);
        rasm_metal_error_destroy(error);
        const bool refused = status == rasm_metal_status_invalid;
        if (!refused) {
            std::fprintf(stderr, "Null denoiser output: expected invalid (%u); got %u\n", rasm_metal_status_invalid, status);
        }
        return refused ? EXIT_SUCCESS : EXIT_FAILURE;
    }
}
