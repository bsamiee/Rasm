#pragma once

#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <span>
#include <vector>

#import <Metal/Metal.h>
#include <magic_enum/magic_enum.hpp>
#include <simd/vector_types.h>

#include "data/parameters/vectors.h"
#include "graphics/vector/paints.h"
#include "rhino/errors.hxx"
#include "rhino/viewport/passes.hxx"

#include "uniforms.hxx"
#include "views.hxx"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct Scene;

struct Stroke_buffers {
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

    std::vector<Piece> pieces;
    std::vector<Stroke_point> points;
    std::vector<vector_stop> stops;
    std::vector<vector_ramp_stop> ramp;
    std::vector<Dash_gap> dashes;
};

class Shaders final : private viewport::Pass_pipelines {
public:
    static auto on(Scene& scene, const viewport::Pass& pass) -> std::expected<std::shared_ptr<Shaders>, values::Rhino_error>;

    using viewport::Pass_pipelines::bind;

    auto strokes() -> Stroke_buffers& { return strokes_; }

    auto stroke(MTLBlendFactor destination, bool projected = false) const -> viewport::Stage;

    auto burst() const -> viewport::Stage;

    auto surface(id<MTLFunction> _Nullable fragment) const -> viewport::Stage;

    auto letters() const -> viewport::Stage;

    auto inset() const -> viewport::Stage;

    auto picture(bool flat, bool sectioned) const -> viewport::Stage;

private:
    enum class Entry : std::uint8_t {
        rhino_widget_stroke_vertex,
        rhino_widget_path_vertex,
        rhino_widget_stroke_fragment,
        rhino_widget_burst_vertex,
        rhino_widget_burst_fragment,
        rhino_widget_surface_vertex,
        rhino_widget_letters_fragment,
        rhino_widget_inset_fragment,
        imaging_present_placed_vertex,
        imaging_present_projected_vertex,
        imaging_present_fragment,
        imaging_present_sectioned_fragment
    };

    Shaders(id<MTLDevice> _Nonnull device, std::array<id<MTLFunction>, magic_enum::enum_count<Entry>()> functions);

    auto at(Entry entry) const -> id<MTLFunction> _Nonnull;

    Stroke_buffers strokes_{};
    std::array<id<MTLFunction>, magic_enum::enum_count<Entry>()> functions_;
    std::optional<viewport::Pass::Format> prepared_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto draw_shaded(const Draw_pass& target, std::invocable<Shaders&, const viewport::Pass&> auto&& draw) -> std::expected<void, values::Rhino_error> {
    return viewport::draw_in_pass(target.pipeline,
        [&](const viewport::Pass& pass) { return Shaders::on(target.scene, pass).and_then([&](const std::shared_ptr<Shaders>& shaders) { return std::invoke(draw, *shaders, pass); }); });
}

auto shared_texture(id<MTLDevice> _Nonnull device, MTLPixelFormat format, NSUInteger width, NSUInteger height, NSUInteger stride, std::span<const std::byte> bytes)
    -> std::expected<id<MTLTexture>, values::Rhino_error>;

auto draw_surface(const viewport::Pass& pass, MTLPrimitiveType type, std::span<const Surface_corner> vertices) -> std::expected<void, values::Rhino_error>;

auto rgba(const ON_Color& color) -> simd_float4;

auto clipped(const View& view, const ON_2dPoint& at) -> simd_float2;

}
