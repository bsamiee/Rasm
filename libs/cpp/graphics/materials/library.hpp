#pragma once

#include <deque>
#include <unordered_map>

#include "graphics/materials/bake.h"
#include "graphics/materials/materials.h"
#include "graphics/scheduling/schedule.hpp"

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

struct material_error {
    material_status status;
    std::string message{};
};

namespace graphics::materials {

struct Listed {
    std::string name;
    std::size_t size;
    std::uint32_t surfaces;
    material_role role;
    float width;
    std::deque<std::string> text{};
    std::deque<std::vector<material_case>> cases{};
    std::deque<std::vector<std::byte>> records{};
    std::vector<material_parameter> parameters{};
    std::vector<material_preset> presets{};
    std::vector<material_member> members{};
};

}

struct material_library {
    std::unique_ptr<graphics::scheduling::Machine> machine;
    id<MTL4CommandQueue> queue;
    std::vector<std::unique_ptr<graphics::materials::Listed>> listings{};
    std::vector<std::unique_ptr<graphics::materials::Listed>> components{};
    std::vector<material_stage> stages{};
    std::vector<material_stage> parts{};
    std::vector<material_channel> channels{};
    std::deque<std::string> names{};

    auto device() const -> id<MTLDevice> { return machine->device(); }

    auto open(const material_shaders& source) -> graphics::scheduling::Outcome<>;

    auto describe() -> void;

    auto listing(std::string_view name) const -> const graphics::materials::Listed* _Nullable;

    auto lanes(std::uint32_t property) const -> std::uint32_t;

    auto binding(const std::string& kernel, NSUInteger slot) const -> id<MTLBufferBinding> _Nullable;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace graphics::materials {

template <typename Item>
auto viewed(const Item* _Nullable first, std::size_t length) -> std::span<const Item> {
#pragma clang unsafe_buffer_usage begin
    return {first, first != nullptr ? length : 0U};
#pragma clang unsafe_buffer_usage end
}

constexpr auto scalar_size(material_scalar scalar) -> std::size_t { return scalar == material_scalar_uint8 ? sizeof(std::uint8_t) : scalar == material_scalar_uint16 ? sizeof(std::uint16_t) : sizeof(float); }

inline auto file_at(const std::string& path) -> NSURL* {
    NSString* const located = @(path.c_str());
    return [NSURL fileURLWithPath:located];
}

inline auto borrowed(void* _Nullable texture) -> id<MTLTexture> _Nullable { return (__bridge id<MTLTexture>)texture; }

auto library_of(material_program& program) -> material_library&;

inline auto answered(const material_error* _Nullable* _Nullable error, graphics::scheduling::Outcome<> outcome) noexcept -> material_status {
    constexpr std::array statuses{
        material_status_done, material_status_failed, material_status_invalid, material_status_missing, material_status_unsupported, material_status_out_of_memory, material_status_stalled
    };
    return graphics::scheduling::answered(error, std::move(outcome), statuses);
}

}

#pragma clang assume_nonnull end
