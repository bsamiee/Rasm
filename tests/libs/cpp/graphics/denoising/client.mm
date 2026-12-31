#include <concepts>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <exception>
#include <expected>
#include <format>
#include <functional>
#include <memory>
#include <print>
#include <string>
#include <string_view>
#include <utility>

#import <Foundation/Foundation.h>
#import <Metal/MTLCommandQueue.h>
#import <Metal/MTLDevice.h>
#include <os/log.h>

#include "graphics/denoising/denoising.h"
#include "graphics/denoising/interface_digest.h"
#include "graphics/scheduling/queue.h"

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto contain(std::invocable auto run) -> int try { return std::invoke(run); } catch (const std::exception& error) {
    const auto message = std::string_view{error.what()};
    os_log_error(OS_LOG_DEFAULT, "%{public}.*s", static_cast<int>(message.size()), message.data());
    return EXIT_FAILURE;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto main() -> int {
    @autoreleasepool {
        const auto verified = [](std::uint64_t digest, scheduling_status expected) static -> std::expected<void, std::string> {
            const auto actual = denoising_interface_verify(digest);
            return actual == expected
                       ? std::expected<void, std::string>{}
                       : std::unexpected{std::format("Installed library returned {} for definition {:#x}, expected {}", std::to_underlying(actual), digest, std::to_underlying(expected))};
        };
        const auto connected = [] static -> std::expected<id<MTLCommandQueue>, std::string> {
            const id<MTLCommandQueue> queue = [MTLCreateSystemDefaultDevice() newCommandQueue];
            return queue != nil ? std::expected<id<MTLCommandQueue>, std::string>{queue} : std::unexpected{std::string{"No Metal command queue"}};
        };
        const auto loaded = [](id<MTLCommandQueue> queue) static -> std::expected<void, std::string> {
            const auto& api = *denoising_interface_read();
            std::unique_ptr<denoising_filter, decltype(api.filter_destroy)> filter{nullptr, api.filter_destroy};
            void* error = nullptr;
            const auto opened = api.filter_create(queue, std::out_ptr(filter), &error);
            NSError* const reason = (__bridge_transfer NSError*)error;
            const bool consistent = (opened == scheduling_status_done && filter && reason == nil) || (opened == scheduling_status_unsupported && !filter && reason != nil);
            NS_VALID_UNTIL_END_OF_SCOPE NSString* const message = reason.localizedDescription;
            const char* const description = message.UTF8String;
            return consistent ? std::expected<void, std::string>{}
                              : std::unexpected{std::format(
                                    "Installed OIDN on {} returned {} {}", queue.device.name.UTF8String, std::to_underlying(opened), description != nullptr ? description : "without a reason")};
        };
        return contain([&] {
            return verified(denoising_interface_digest, scheduling_status_done)
                .and_then([&] { return verified(denoising_interface_digest ^ 1ULL, scheduling_status_unsupported); })
                .and_then(connected)
                .and_then(loaded)
                .transform_error([](const std::string& message) static {
                    std::println(stderr, "{}", message);
                    return EXIT_FAILURE;
                })
                .error_or(EXIT_SUCCESS);
        });
    }
}
