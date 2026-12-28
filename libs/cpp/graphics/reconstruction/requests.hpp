#pragma once

#import <Foundation/NSArray.h>
#import <Metal/MTLCommandBuffer.h>
#import <Metal/MTLDevice.h>
#import <Metal/MTLTexture.h>
#include <objc/objc.h>

#include <algorithm>
#include <expected>
#include <optional>
#include <string_view>

#include "data/outcomes/borrowed.hpp"
#include "graphics/scheduling/outcome.hpp"

#pragma clang assume_nonnull begin

namespace graphics::reconstruction {

// --- [TYPES] ---------------------------------------------------------------------------

struct Extent {
    NSUInteger width;
    NSUInteger height;

    static auto of(id<MTLTexture> _Nullable image) -> Extent { return {.width = image.width, .height = image.height}; }

    auto operator==(const Extent&) const noexcept -> bool = default;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REFUSALS]

inline auto check_texture(id<MTLTexture> _Nullable image, id<MTLDevice> device, Extent size, std::string_view field, bool needed) -> std::expected<void, scheduling::Failure> {
    return scheduling::valid(
        {{.holds = image != nil || !needed, .reason = "is missing", .control = field, .cause = scheduling::Cause::missing},
            {.holds = image == nil || image.device == device, .reason = "belongs to another device", .control = field},
            {.holds = image == nil || (image.textureType == MTLTextureType2D && image.storageMode != MTLStorageModeMemoryless),
                .reason = "must be a two-dimensional texture that stays in memory",
                .control = field},
            {.holds = image == nil || Extent::of(image) == size, .reason = "differs in size from the pictures it goes with", .control = field}});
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
