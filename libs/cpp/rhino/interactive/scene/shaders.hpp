#pragma once

#import <Metal/Metal.h>
#include <simd/vector_types.h>

#include <array>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <optional>
#include <span>
#include <variant>
#include <vector>

#include "rhino/interactive/scene/effects.hpp"
#include "rhino/interactive/scene/evaluations.hpp"

namespace rhino::interactive::scene {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Fragment : std::uint8_t { ink, gradient, dust, magnified };

// --- [CONSTANTS] -----------------------------------------------------------------------

inline constexpr std::size_t inline_buffer_limit = 4096UZ;

// --- [MODELS] --------------------------------------------------------------------------

struct Piece {
    struct Node {
        simd_float4 clip;
        ON_3dPoint at;
        double reach;
        float along;
    };

    Node head;
    Node tail;
};

// --- [SERVICES] ------------------------------------------------------------------------

struct Shaders;

struct Render_pass {
    struct Format {
        NSUInteger samples;
        std::array<MTLPixelFormat, 2> colors;
        MTLPixelFormat depth;
        MTLPixelFormat stencil;

        auto operator==(const Format&) const -> bool = default;
    };

    struct Stroke_buffers {
        std::vector<Piece> pieces;
        std::vector<Stroke_point> points;
        std::vector<Gradient_stop> stops;
    };

    std::shared_ptr<Shaders> shaders;
    id<MTLRenderCommandEncoder> encoder;
    Format format;

    auto stroke() const [[clang::lifetimebound]] -> Stroke_buffers&;

    auto bound(std::variant<Fragment, id<MTLFunction>> source, Occlusion occlusion = Occlusion::front, MTLBlendFactor destination = MTLBlendFactorOneMinusSourceAlpha) const
        -> std::optional<id<MTLRenderCommandEncoder>>;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto render_pass_of(Scene& state, CRhinoDisplayPipeline& pipeline) -> std::optional<Render_pass>;

auto bind_rows(id<MTLRenderCommandEncoder> encoder, std::span<const std::byte> bytes) -> std::optional<id<MTLRenderCommandEncoder>>;

auto draw_surface(id<MTLRenderCommandEncoder> encoder, const std::array<Surface_vertex, 4>& corners) -> void;

auto packed(const ON_3dPoint& point) -> packed_float3;

auto rgba(const ON_Color& color) -> simd_float4;

auto clip_xform_of(const View& view) -> std::optional<ON_Xform>;

auto clipped(const ON_4dPoint& transformed) -> simd_float4;

auto clipped(const View& view, const ON_2dPoint& at) -> simd_float2;

}
