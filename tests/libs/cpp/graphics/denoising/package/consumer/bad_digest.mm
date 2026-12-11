#import <Metal/MTLCommandQueue.h>
#import <Metal/MTLDevice.h>

#include <cstdio>
#include <cstdlib>
#include <memory>

#include "graphics/denoising/denoiser.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main() -> int {
    @autoreleasepool {
        const id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        const id<MTLCommandQueue> queue = [device newCommandQueue];
        if (queue == nil) {
            std::fputs("No Metal command queue for installed OIDN consumer\n", stderr);
            return EXIT_FAILURE;
        }

        const auto destroy = [](rasm_metal_denoiser* denoiser) static noexcept { rasm_metal_denoiser_destroy(denoiser); };
        rasm_metal_denoiser* denoiser = nullptr;
        rasm_metal_error* error = nullptr;
        const auto opened = rasm_metal_denoiser_create(RASM_DENOISING_INTERFACE_DIGEST, (__bridge void*)queue, &denoiser, &error);
        const std::unique_ptr<rasm_metal_denoiser, decltype(destroy)> owner{denoiser};
        if (opened != rasm_metal_status_done || !owner || error != nullptr) {
            std::fprintf(stderr,
                         "Installed OIDN positive control: expected done (%u); got %u%s%s\n",
                         rasm_metal_status_done,
                         opened,
                         error == nullptr ? "" : ": ",
                         error == nullptr ? "" : rasm_metal_error_message_read(error));
            rasm_metal_error_destroy(error);
            return EXIT_FAILURE;
        }

        const auto rejected = rasm_metal_denoiser_create(RASM_DENOISING_INTERFACE_DIGEST ^ 1ULL, (__bridge void*)queue, &denoiser, &error);
        const decltype(owner) unexpected{denoiser != owner.get() ? denoiser : nullptr};
        const bool refused = rejected == rasm_metal_status_invalid && denoiser == nullptr && error == nullptr;
        rasm_metal_error_destroy(error);
        if (!refused) {
            std::fprintf(stderr, "Wrong digest: expected invalid (%u) and cleared outputs; got %u, denoiser returned: %d\n", rasm_metal_status_invalid, rejected, denoiser != nullptr);
        }
        return refused ? EXIT_SUCCESS : EXIT_FAILURE;
    }
}
