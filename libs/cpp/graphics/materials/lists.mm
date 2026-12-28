#include "lists.hpp"

#import <Metal/MTLTexture.h>

#include <algorithm>
#include <bit>

#include "graphics/scheduling/transients.hpp"

namespace graphics::materials {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto linked(id<MTLDevice> device, const Record_bytes& record, const Record_blocks& blocks) -> std::expected<id<MTLBuffer>, scheduling::Failure> {
    return scheduling::buffer(device, blocks.size(), MTLResourceStorageModeShared).transform([&](id<MTLBuffer> made) {
#pragma clang unsafe_buffer_usage begin
        const std::span contents{static_cast<std::byte*>(made.contents), blocks.size()};
#pragma clang unsafe_buffer_usage end
        blocks.write(contents, made.gpuAddress);
        std::ranges::for_each(record.pictures, [&](const Picture_slot& held) {
            auto slot = got<field_picture_slot>(record.at(held.at));
            const id<MTLTexture> texture = (__bridge id<MTLTexture>)slot.texture;
            slot.texture = texture != nil ? std::bit_cast<void*>(texture.gpuResourceID) : nullptr;
            slot.path = nullptr;
            put(contents.subspan(blocks.place(held.at)), slot);
        });
        return made;
    });
}

}
