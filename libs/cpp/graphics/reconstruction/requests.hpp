#pragma once

#import <Foundation/NSArray.h>
#import <Metal/MTLCommandBuffer.h>
#import <Metal/MTLDevice.h>
#import <Metal/MTLTexture.h>
#include <objc/objc.h>

#include <algorithm>
#include <cstdint>
#include <expected>
#include <format>
#include <initializer_list>
#include <optional>
#include <string>
#include <string_view>
#include <utility>

#include "data/outcomes/borrowed.hpp"
#include "graphics/scheduling/outcome.hpp"
#include "graphics/scheduling/status.h"

#pragma clang assume_nonnull begin

namespace graphics::reconstruction {

// --- [TYPES] ---------------------------------------------------------------------------

struct Extent {
    NSUInteger width;
    NSUInteger height;

    static auto of(id<MTLTexture> _Nullable image) -> Extent { return {.width = image.width, .height = image.height}; }

    auto operator==(const Extent&) const noexcept -> bool = default;
};

struct Check {
    bool holds;
    std::string_view field;
    std::string_view reason;
    scheduling::Cause cause{scheduling::Cause::invalid};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REFUSALS]

inline auto accepted(std::initializer_list<Check> checks) -> std::expected<void, scheduling::Failure> {
    const auto* const broken = std::ranges::find(checks, false, &Check::holds);
    const auto refused = [](const Check& check) static {
        const std::string field{check.field};
        return std::unexpected{scheduling::Failure{
            .cause = check.cause, .message = std::format("{} {}", field, check.reason), .place = field, .details = {scheduling::Detail{.key = SCHEDULING_ERROR_CONTROL_KEY, .value = field}}
        }};
    };
    return broken != checks.end() ? refused(*broken) : std::expected<void, scheduling::Failure>{};
}

inline auto check_texture(id<MTLTexture> _Nullable image, id<MTLDevice> device, Extent size, std::string_view field, bool needed) -> std::expected<void, scheduling::Failure> {
    return accepted(
        {{.holds = image != nil || !needed, .field = field, .reason = "is missing", .cause = scheduling::Cause::missing},
            {.holds = image == nil || image.device == device, .field = field, .reason = "belongs to another device"},
            {.holds = image == nil || (image.textureType == MTLTextureType2D && image.storageMode != MTLStorageModeMemoryless),
                .field = field,
                .reason = "must be a two-dimensional texture that stays in memory"},
            {.holds = image == nil || Extent::of(image) == size, .field = field, .reason = "differs in size from the pictures it goes with"}});
}

// --- [LIFETIMES]

inline auto hand_over(NSArray* held, id<MTLCommandBuffer> _Nullable keeper, void* _Nullable* _Nullable resources) -> void {
    const auto alone = resources == nullptr ? scheduling::filled(keeper) : std::nullopt;
    std::ranges::for_each(alone, [&](id<MTLCommandBuffer> commands) {
        [commands addCompletedHandler:^(id<MTLCommandBuffer>) {
            (void)held;
        }];
    });
    std::ranges::for_each(data::outcomes::borrowed(resources), [&](void* _Nullable& into) { into = (__bridge_retained void*)held; });
}

}

#pragma clang assume_nonnull end
