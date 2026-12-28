#pragma once

#import <Metal/Metal.h>
#include <magic_enum/magic_enum.hpp>
#include <simd/vector_types.h>

#include <array>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <span>
#include <vector>

#include "data/parameters/vectors.h"
#include "graphics/vector/paints.h"
#include "rhino/errors.hxx"
#include "rhino/viewport/passes.hxx"
#include "uniforms.hxx"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct Draw_pass;
struct Scene;
struct View;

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
    std::vector<rhino_widget_stroke_point> points;
    std::vector<vector_stop> stops;
    std::vector<vector_ramp_stop> ramp;
    std::vector<rhino_widget_dash_gap> dashes;
};

class Shaders {
public:
    static auto open(id<MTLDevice> _Nonnull device) -> std::expected<std::shared_ptr<Shaders>, values::Rhino_error>;

    auto pipelines() -> viewport::Pass_pipelines& { return pipelines_; }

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

    std::array<id<MTLFunction>, magic_enum::enum_count<Entry>()> functions_;
    viewport::Pass_pipelines pipelines_;
    Stroke_buffers strokes_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto draw_shaded(const Draw_pass& target, const std::function<std::expected<void, values::Rhino_error>(Shaders&, const viewport::Pass&)>& draw) -> std::expected<void, values::Rhino_error>;

auto draw_surface(id<MTLRenderCommandEncoder> _Nonnull encoder, MTLPrimitiveType type, std::span<const rhino_widget_surface_corner> vertices) -> std::expected<void, values::Rhino_error>;

auto packed(const ON_3dPoint& point) -> packed_float3;

auto packed(const ON_Xform& to_clip) -> packed_float4x4;

auto rgba(const ON_Color& color) -> simd_float4;

auto clipped(const ON_4dPoint& transformed) -> simd_float4;

auto clipped(const View& view, const ON_2dPoint& at) -> simd_float2;

}
