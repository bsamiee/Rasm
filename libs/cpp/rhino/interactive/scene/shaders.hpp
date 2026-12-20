#pragma once

#import <Metal/Metal.h>
#include <simd/vector_types.h>

#include <array>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <optional>
#include <span>
#include <variant>
#include <vector>

#include "rhino/interactive/scene/effects.hpp"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/viewport/frames.h"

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
        std::vector<Dash_gap> dashes;
    };

    Render_pass(std::shared_ptr<Shaders> owner, const rhino_frame& active [[clang::lifetimebound]], const rhino_frame_pass& pass [[clang::lifetimebound]]);

    Render_pass(const Render_pass&) = delete;
    auto operator=(const Render_pass&) -> Render_pass& = delete;

    std::shared_ptr<Shaders> shaders;
    __unsafe_unretained id<MTLRenderCommandEncoder> encoder;
    Format format;
    std::reference_wrapper<const rhino_frame> frame;
    std::reference_wrapper<const rhino_frame_pass> metadata;

    auto stroke() const [[clang::lifetimebound]] -> Stroke_buffers&;

    auto projection() const -> std::optional<ON_Xform>;

    auto bound(std::variant<Fragment, id<MTLFunction>> source, Occlusion occlusion = Occlusion::front, MTLBlendFactor destination = MTLBlendFactorOneMinusSourceAlpha) const
        -> std::optional<id<MTLRenderCommandEncoder>>;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto draw_in_pass(Scene& state, CRhinoDisplayPipeline& pipeline, const std::function<bool(const Render_pass&)>& draw) -> bool;

auto bind_rows(id<MTLRenderCommandEncoder> encoder, std::span<const std::byte> bytes, NSUInteger index) -> std::optional<id<MTLRenderCommandEncoder>>;

auto draw_surface(id<MTLRenderCommandEncoder> encoder, const std::array<Surface_vertex, 4>& corners) -> void;

auto draw_surface(id<MTLRenderCommandEncoder> encoder, std::span<const Surface_vertex> triangles) -> bool;

auto packed(const ON_3dPoint& point) -> packed_float3;

auto rgba(const ON_Color& color) -> simd_float4;

auto clipped(const ON_4dPoint& transformed) -> simd_float4;

auto clipped(const View& view, const ON_2dPoint& at) -> simd_float2;

}
