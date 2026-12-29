#pragma once

#import <Metal/Metal.h>
#include <magic_enum/magic_enum.hpp>

#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <optional>
#include <ranges>
#include <span>
#include <type_traits>
#include <vector>

#include "data/parameters/vectors.h"
#include "frames.h"
#include "rhino/errors.hxx"
#include "rhino/threads.hxx"

namespace graphics::scheduling {

struct Failure;

}

namespace rhino::viewport {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr auto inline_bytes = 4096UZ;

// --- [TYPES] ---------------------------------------------------------------------------

struct Depth_test {
    enum class Shown : std::uint8_t { behind, before, always };

    Shown shown{Shown::always};
    bool written{};
};

struct Pass {
    struct Format {
        NSUInteger samples;
        std::array<MTLPixelFormat, 2> colors;
        MTLPixelFormat depth;
        MTLPixelFormat stencil;

        auto operator==(const Format&) const -> bool = default;
    };

    __unsafe_unretained id<MTLRenderCommandEncoder> _Nonnull encoder;
    Format format;
    std::reference_wrapper<const rhino_frame> frame;
    std::reference_wrapper<const rhino_frame_pass> metadata;

    auto projection() const -> std::optional<ON_Xform>;

    auto bind(std::span<const std::byte> bytes, MTLRenderStages stages, NSUInteger index) const -> std::expected<void, values::Rhino_error>;

    template <typename Record>
        requires std::is_trivially_copyable_v<Record> && (!std::ranges::range<Record>) && (!std::is_pointer_v<Record>) && (!std::is_convertible_v<Record, id>)
    auto bind(const Record& value, MTLRenderStages stages, NSUInteger index) const -> std::expected<void, values::Rhino_error> {
        return bind(std::as_bytes(std::span{&value, 1UZ}), stages, index);
    }
};

struct Stage {
    id<MTLFunction> _Nullable vertex;
    id<MTLFunction> _Nullable fragment;
    MTLBlendFactor destination{MTLBlendFactorOneMinusSourceAlpha};
    MTLPrimitiveTopologyClass topology{MTLPrimitiveTopologyClassTriangle};
};

class Pass_pipelines {
public:
    explicit Pass_pipelines(id<MTLDevice> _Nonnull device);

    auto device() const -> id<MTLDevice> _Nonnull { return device_; }

    auto prepare(const Pass::Format& format, std::span<const Stage> stages) -> void;

    auto bind(const Pass& pass, const Stage& stage, Depth_test depth = {}) -> std::expected<void, values::Rhino_error>;

private:
    struct Compiled {
        __weak id<MTLFunction> _Nullable vertex{};
        __weak id<MTLFunction> _Nullable fragment{};
        id<MTLRenderPipelineState> _Nullable state{};
        MTLBlendFactor destination{};
        MTLPrimitiveTopologyClass topology{};
        Pass::Format format{};
    };

    auto compiled(const Pass::Format& format, const Stage& stage) const -> Compiled;

    auto cached(const Pass::Format& format, const Stage& stage) const -> std::optional<id<MTLRenderPipelineState>>;

    id<MTLDevice> _Nonnull device_;
    std::array<std::array<id<MTLDepthStencilState>, 2>, magic_enum::enum_count<Depth_test::Shown>()> depths_;
    std::vector<Compiled> compiled_{};
    values::Unfair_lock gate_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline constexpr auto packed = [](const auto& at) static { return packed_float3{.x = static_cast<float>(at.x), .y = static_cast<float>(at.y), .z = static_cast<float>(at.z)}; };

auto metal_clip(const ON_4dPoint& point) -> simd_float4;

auto metal_clip(const ON_Xform& projection) -> packed_float4x4;

auto draw_in_pass(CRhinoDisplayPipeline& pipeline, const std::function<std::expected<void, values::Rhino_error>(const Pass&)>& draw) -> std::expected<void, values::Rhino_error>;

auto refusal_of(const graphics::scheduling::Failure& failure) -> values::Rhino_error;

auto library_of(id<MTLDevice> _Nonnull device) -> std::expected<id<MTLLibrary>, values::Rhino_error>;

}
