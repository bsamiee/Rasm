#import <Metal/Metal.h>
#include <simd/packed.h>
#include <simd/vector_types.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstdint>
#include <expected>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/imaging/pixel_format.h"
#include "graphics/imaging/presentation.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/primitives.h"
#include "primitives.hpp"
#include "rhino/arguments.hpp"
#include "rhino/errors.hpp"
#include "rhino/geometry.h"
#include "rhino/geometry.hpp"
#include "rhino/viewport/frames.h"
#include "rhino/viewport/passes.hpp"
#include "rhino/widgets/drawing/shaders.hpp"
#include "rhino/widgets/drawing/uniforms.hpp"
#include "rhino/widgets/drawing/views.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/evaluations.hpp"
#include "rhino/widgets/lists/lists.hpp"
#include "rhino/widgets/lists/readers.hpp"
#include "rhino/widgets/lists/rows.hpp"
#include "rhino/widgets/lists/scenes.hpp"
#include "rhino/widgets/motion/scalars.hpp"
#include "rhino/widgets/styles/styles.hpp"
#include "rhino/widgets/styles/transitions.hpp"

namespace rhino::widgets {

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto clipped_field(std::span<const ON_2dPoint> outline, const ON_Xform& model, const ON_Plane& plane, std::span<const ON_PlaneEquation> planes) -> std::vector<ON_2dPoint> {
    const auto clip = [&](const std::vector<ON_2dPoint>& polygon, const ON_PlaneEquation& boundary) {
        const auto distance = [&](const ON_2dPoint& at) { return boundary.ValueAt(model * plane.PointAt(at.x, at.y)); };
        const auto cut = [&](const ON_2dPoint& from, const ON_2dPoint& to) {
            const double start = distance(from);
            const double finish = distance(to);
            const auto crossing = [&] { return from + (start / (start - finish)) * (to - from); };
            const bool enters = start > 0.0 && finish < 0.0;
            const bool exits = start < 0.0 && finish > 0.0;
            return std::array{enters || exits ? std::optional{crossing()} : std::nullopt, finish <= 0.0 ? std::optional{to} : std::nullopt};
        };
        const auto edges = [&] {
            return std::views::concat(std::views::single(polygon.back()), polygon) | std::views::pairwise_transform(cut) | std::views::join | std::views::join | std::ranges::to<std::vector>();
        };
        return polygon.empty() ? polygon : edges();
    };
    return std::ranges::fold_left(planes, std::vector<ON_2dPoint>{std::from_range, outline}, clip);
}

}

auto draw_effect(Scene& state, const Reader& reader, const rhino_field& field, const Resolved_style& style, viewport::Depth_test::Shown shown, const View& view, CRhinoDisplayPipeline& pipeline)
    -> std::expected<void, values::Rhino_error> {
    const ON_Plane plane = *values::plane_of(field.plane);
    const ON_Xform model = pipeline.ModelTransform();
    const std::array outline{ON_2dPoint{field.left, field.bottom}, ON_2dPoint{field.right, field.bottom}, ON_2dPoint{field.right, field.top}, ON_2dPoint{field.left, field.top}};
    const auto clipping = clip_planes(pipeline);
    const auto footprint = clipped_field(outline, model, plane, std::span{clipping});
    const auto shade = [&](Shaders& shaders, const viewport::Pass& pass) {
        const auto encode = [&](const ON_Xform& projection) {
            const auto scalars = slice(reader.rows().scalars, field.scalars)
                                 | std::views::transform([&](const rhino_scalar& scalar) { return static_cast<float>(evaluate(reader, scalar)); })
                                 | std::ranges::to<std::vector>();
            const auto hand = reader.pointer().and_then([&](const ON_2dPoint& at) {
                ON_Line ray;
                ON_Plane surface = plane;
                double parameter{};
                const bool hit = view.viewport && surface.Transform(model) && view.viewport->GetFrustumLine(at.x, at.y, ray) && ON_Intersect(ray, surface, &parameter);
                return hit ? std::optional{ray.PointAt(parameter)} : std::nullopt;
            });
            const simd_float4 pointer =
                hand.transform([](const ON_3dPoint& point) static { return simd_float4{static_cast<float>(point.x), static_cast<float>(point.y), static_cast<float>(point.z), 1.0F}; })
                    .value_or(simd_float4{});
            const simd_float4 tint = rgba(with_opacity(style.fill, style.opacity));
            const auto corner = [&](const ON_2dPoint& at) {
                const ON_3dPoint world = model * plane.PointAt(at.x, at.y);
                return rhino_widget_surface_vertex{.clip = clipped(projection * ON_4dPoint{world}), .world = packed(world), .plane = {static_cast<float>(at.x), static_cast<float>(at.y)}};
            };
            const auto fan = [first = corner(footprint.front()), &corner](const ON_2dPoint& from, const ON_2dPoint& to) { return std::array{first, corner(from), corner(to)}; };
            const auto vertices = footprint | std::views::drop(1U) | std::views::pairwise_transform(fan) | std::views::join | std::ranges::to<std::vector>();
            return shaders.pipelines()
                .bind(pass, shaders.surface((__bridge id<MTLFunction>)field.program), {.shown = shown})
                .and_then([&] { return scalars.empty() ? values::all() : viewport::bind_bytes(pass.encoder, std::as_bytes(std::span{scalars}), MTLRenderStageFragment, 1U); })
                .and_then([&] {
                    [pass.encoder setFragmentBytes:&pointer length:sizeof(pointer) atIndex:0U];
                    [pass.encoder setFragmentBytes:&tint length:sizeof(tint) atIndex:2U];
                    return draw_surface(pass.encoder, MTLPrimitiveTypeTriangle, vertices);
                });
        };
        return values::present(pass.projection(), values::Rhino_error::invalid).and_then(encode);
    };
    return footprint.size() < 3U ? values::all() : draw_shaded(state, pipeline, shade);
}

auto draw_effect(Scene& state, const Reader& reader, const rhino_burst& burst, const ON_3dPoint& at, const Resolved_style& style, CRhinoDisplayPipeline& pipeline)
    -> std::expected<void, values::Rhino_error> {
    const auto& starts = reader.list().bursts;
    const auto start = starts.find({reader.part(), burst.seed});
    const auto& frame = reader.evaluation().frame;
    const auto progress =
        start != starts.end() && !reader.evaluation().complete && frame && burst.count > 0U ? std::optional{static_cast<float>(Clock::elapsed(start->second, frame->at) / burst.span)} : std::nullopt;
    const auto scatter = [&](float elapsed) {
        const ON_3dPoint world = pipeline.ModelTransform() * at;
        const simd_float4 color = rgba(with_opacity(style.stroke, style.opacity * (1.0 - double{elapsed})));
        const double diameter = 2.0 * std::max(style.extent, style.width) * style.dpi;
        return draw_shaded(state, pipeline, [&](Shaders& shaders, const viewport::Pass& pass) {
            const auto& port = pass.metadata.get().viewport_port;
            const auto encode = [&](const ON_3dPoint& center) {
                return shaders.pipelines().bind(pass, shaders.burst()).transform([&] {
                    const rhino_widget_burst_uniforms uniforms{
                        .color = color,
                        .center = {static_cast<float>(center.x), static_cast<float>(center.y)},
                        .extent = {static_cast<float>(diameter / port.width), static_cast<float>(diameter / port.height)},
                        .seed = burst.seed,
                        .progress = elapsed,
                        .point_size = static_cast<float>(style.dpi),
                        .swelling = 3.0F,
                        .solid = 0.3F
                    };
                    [pass.encoder setVertexBytes:&uniforms length:sizeof(uniforms) atIndex:0U];
                    [pass.encoder setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:0U];
                    [pass.encoder drawPrimitives:MTLPrimitiveTypePoint vertexStart:0U vertexCount:burst.count];
                });
            };
            return values::present(port.width > 0 && port.height > 0 ? pass.projection() : std::nullopt, values::Rhino_error::invalid).and_then([&](const ON_Xform& projection) {
                return projected(projection, world).transform(encode).value_or(values::all());
            });
        });
    };
    return progress.and_then([](float elapsed) static { return elapsed >= 0.0F && elapsed < 1.0F ? std::optional{elapsed} : std::nullopt; }).transform(scatter).value_or(values::all());
}

// --- [PICTURES]

auto sheet_of(const rhino_picture& picture) -> ON_Xform {
    const ON_Plane camera = *values::plane_of(picture.camera);
    const auto at = [&](double across, double up) { return camera.PointAt(across, up, -picture.depth); };
    const ON_3dPoint corner = at(picture.across.t0, picture.up.t1);
    return ON_Xform{corner, at(picture.across.t1, picture.up.t1) - corner, at(picture.across.t0, picture.up.t0) - corner, camera.zaxis};
}

auto ask_picture(const Reader& reader, std::uint32_t primitive, const List& live, CRhinoDisplayPipeline& pipeline, std::optional<const viewport::Pass&> pass, const ON_BoundingBox& area)
    -> std::optional<rhino_picture_frame> {
    const rhino_picture_request request{
        .frame = pass ? &pass->frame.get() : nullptr,
        .pass = pass ? &pass->metadata.get() : nullptr,
        .pipeline = &pipeline,
        .area = std::bit_cast<rhino_bounding_box>(area),
        .definition = reader.list().defined,
        .part = reader.part(),
        .primitive = primitive
    };
    rhino_picture_frame frame{};
    return live.registration.ask(&rhino_display_callbacks::picture, &request, &frame) && frame.texture != nullptr ? std::optional{frame} : std::nullopt;
}

namespace {

auto area_of(const rhino_picture& picture, const ON_Xform& screen, const ON_BoundingBox& port) -> std::optional<ON_BoundingBox> {
    const auto projected = [&] {
        const auto include = [placed = screen * sheet_of(picture)](const std::optional<ON_BoundingBox>& box, const ON_3dPoint& corner) {
            return box.and_then(
                [&](const ON_BoundingBox& held) { return screen_point(placed, corner).transform([&](const ON_2dPoint& at) { return united(held, ON_BoundingBox{ON_3dPoint{at}, ON_3dPoint{at}}); }); });
        };
        const std::array corners{ON_3dPoint{0.0, 0.0, 0.0}, ON_3dPoint{1.0, 0.0, 0.0}, ON_3dPoint{1.0, 1.0, 0.0}, ON_3dPoint{0.0, 1.0, 0.0}};
        return std::ranges::fold_left(corners, std::optional{ON_BoundingBox::EmptyBoundingBox}, include);
    };
    const auto fitted = [&] {
        const ON_3dVector room = port.Diagonal();
        const double scale = std::min(room.x / picture.width, room.y / picture.height);
        const ON_3dVector half{0.5 * scale * picture.width, 0.5 * scale * picture.height, 0.0};
        return ON_BoundingBox{port.Center() - half, port.Center() + half};
    };
    switch (picture.projection) {
    case rhino_picture_projection_matched:
        return projected();
    case rhino_picture_projection_screen:
        return fitted();
    case rhino_picture_projection_standing:
    case rhino_picture_projection_worn:
        return port;
    }
    __builtin_verbose_trap("drawing", "projection outside rhino_picture_projection");
}

auto source_of(const rhino_picture& picture, const ON_Xform& screen, const ON_BoundingBox& area) -> ON_Xform {
    const auto within = [&area] {
        const ON_3dVector size = area.Diagonal();
        return ON_Xform::DiagonalTransformation(1.0 / size.x, 1.0 / size.y, 1.0) * ON_Xform::TranslationTransformation(-area.m_min.x, -area.m_min.y, 0.0);
    };
    const auto across_sheet = [&] {
        const ON_Xform sheet = screen * sheet_of(picture);
        const auto& [across, down, depth, w] = sheet.m_xform;
        return ON_Xform{across[0], across[1], 0.0, across[3], down[0], down[1], 0.0, down[3], 0.0, 0.0, 1.0, 0.0, w[0], w[1], 0.0, w[3]}.Inverse();
    };
    return lies_flat(picture) ? within() : across_sheet();
}

auto is_among(MTLPixelFormat format, std::same_as<MTLPixelFormat> auto... formats) -> bool { return ((format == formats) || ...); }

auto color_of(const rhino_picture_frame& frame, MTLPixelFormat source, MTLPixelFormat target) -> Present_color {
    const auto encoding = [](MTLPixelFormat format, shading_color_primaries primaries, bool linear) static {
        const bool decoded = linear || pixel_format_layout(format, MTLBlitOptionNone).srgb;
        return metal_pixel_encoding{.encoding = {.primaries = primaries, .transfer = decoded ? shading_color_transfer_linear : shading_color_transfer_srgb}, .alpha = metal_pixel_alpha_premultiplied};
    };
    const bool wide = frame.primaries == rhino_picture_primaries_display_p3;
    const auto converted = [&] {
        return Present_color{
            .source = encoding(source, wide ? shading_color_primaries_display_p3 : shading_color_primaries_rec709, frame.linear),
            .destination = encoding(target, shading_color_primaries_rec709, false),
            .source_peak = frame.headroom,
            .destination_peak = frame.headroom > 1.0F ? 1.0F : 0.0F,
            .levels = is_among(target, MTLPixelFormatRGBA8Unorm, MTLPixelFormatBGRA8Unorm)       ? 255.0F
                      : is_among(target, MTLPixelFormatRGB10A2Unorm, MTLPixelFormatBGR10A2Unorm) ? 1023.0F
                                                                                                 : 0.0F,
            .frame = 0U
        };
    };
    return frame.primaries == rhino_picture_primaries_target ? Present_color{} : converted();
}

auto packed(const ON_Xform& to_clip) -> metal_packed_float4x4 {
    const auto column = [&to_clip](const ON_4dPoint& axis) {
        const simd_float4 at = clipped(to_clip * axis);
        return packed_float4{at.x, at.y, at.z, at.w};
    };
    return {.rows = {column({1.0, 0.0, 0.0, 0.0}), column({0.0, 1.0, 0.0, 0.0}), column({0.0, 0.0, 1.0, 0.0}), column({0.0, 0.0, 0.0, 1.0})}};
}

auto sections_of(const rhino_frame_pass& pass, const ON_Xform& world_to_clip) -> std::vector<simd_float4> {
    const auto turned = [clip_to_world = world_to_clip.Inverse()](const rhino_frame_plane& plane) {
        const ON_4dPoint held = ON_4dPoint{plane.x, plane.y, plane.z, plane.w} * clip_to_world;
        const double most = held.MaximumCoordinate();
        return simd_float4{static_cast<float>(held.x / most), static_cast<float>(held.y / most), static_cast<float>(-2.0 * held.z / most), static_cast<float>((held.z + held.w) / most)};
    };
    return values::elements_of(pass.clip_planes, pass.clip_plane_count).value_or(std::span<const rhino_frame_plane>{}) | std::views::transform(turned) | std::ranges::to<std::vector>();
}

auto lens_of(const rhino_picture& picture) -> shading_camera_lens {
    const double unit = picture.parallel ? 1.0 / picture.meters_per_unit : picture.depth;
    const ON_Interval across{picture.across.t0, picture.across.t1};
    const ON_Interval up{picture.up.t0, picture.up.t1};
    return {
        .kind = picture.parallel ? shading_camera_projection_orthographic : shading_camera_projection_rectilinear,
        .width = 1U,
        .height = 1U,
        .center = {static_cast<float>(across.Mid() / unit), static_cast<float>(up.Mid() / unit)},
        .size = {static_cast<float>(across.Length() / unit), static_cast<float>(up.Length() / unit)},
        .factor = 0.0F,
        .sweep = 0.0F,
        .panini = {},
        .distortion = {}
    };
}

auto projected_uniforms(const rhino_picture& picture, const ON_Xform& model_to_clip, bool worn, const Present_uniforms& presentation) -> Present_projected_uniforms {
    const ON_Plane camera = *values::plane_of(picture.camera);
    const ON_Xform placed = ON_Xform{camera.origin, camera.xaxis, camera.yaxis, camera.zaxis} * ON_Xform::DiagonalTransformation(1.0 / picture.meters_per_unit);
    return {
        .world_to_clip = packed(model_to_clip * placed),
        .camera = {.view_to_world = {.rows = {{1.0F, 0.0F, 0.0F, 0.0F}, {0.0F, 1.0F, 0.0F, 0.0F}, {0.0F, 0.0F, 1.0F, 0.0F}, {0.0F, 0.0F, 0.0F, 1.0F}}}, .lens = lens_of(picture)},
        .sheet_depth = static_cast<float>(picture.depth * picture.meters_per_unit),
        .silhouette_threshold = static_cast<float>(picture.largest_jump),
        .columns = worn ? picture.columns : 1U,
        .rows = worn ? picture.rows : 1U,
        .worn = worn ? 1U : 0U,
        .presentation = presentation
    };
}

}

auto draw_effect(Scene& state,
    const Reader& reader,
    const rhino_picture& picture,
    std::uint32_t primitive,
    const Resolved_style& style,
    viewport::Depth_test::Shown shown,
    const View& view,
    CRhinoDisplayPipeline& pipeline,
    const List& live) -> std::expected<void, values::Rhino_error> {
    const ON_Xform model = pipeline.ModelTransform();
    const ON_Xform screen = view.device * model;
    const ON_BoundingBox port = room_of(view);
    const bool flat = lies_flat(picture);
    const auto snapped = [snaps = flat && picture.snaps_to_pixels](double at, double pixels = 1.0) { return snaps ? std::nearbyint(at * pixels) / pixels : at; };
    const auto aligned = [&](const ON_BoundingBox& box) {
        return ON_BoundingBox{ON_3dPoint{snapped(box.m_min.x), snapped(box.m_min.y), 0.0}, ON_3dPoint{snapped(box.m_max.x), snapped(box.m_max.y), 0.0}};
    };
    const ON_BoundingBox area = area_of(picture, screen, port).transform(aligned).value_or(ON_BoundingBox::EmptyBoundingBox);
    const ON_3dVector size = area.Diagonal();
    const ON_Interval across{snapped(picture.crop_across.t0, size.x), snapped(picture.crop_across.t1, size.x)};
    const ON_Interval down{snapped(picture.crop_down.t0, size.y), snapped(picture.crop_down.t1, size.y)};
    const auto cropped = [&] {
        const auto at = [&](int end) { return area.m_min + ON_3dVector{across[end] * size.x, down[end] * size.y, 0.0}; };
        return ON_BoundingBox{at(0), at(1)};
    };
    std::optional<ON_Xform>& pictured = reader.cache(primitive).pictured;
    pictured.reset();
    const auto encode = [&](Shaders& shaders, const viewport::Pass& pass, const rhino_picture_frame& given) {
        const id<MTLTexture> texture = (__bridge id<MTLTexture>)given.texture;
        const id<MTLTexture> depth = picture.projection == rhino_picture_projection_worn ? (__bridge id<MTLTexture>)given.depth : nil;
        const bool unfiltered = !pass.encoder.device.supports32BitFloatFiltering && is_among(texture.pixelFormat, MTLPixelFormatR32Float, MTLPixelFormatRG32Float, MTLPixelFormatRGBA32Float);
        const float share = picture.projection == rhino_picture_projection_worn && depth == nil ? picture.fallback_opacity : 1.0F;
        const auto submit = [&](const auto& placed, NSUInteger slot, NSUInteger count, const Present_uniforms& uniforms, std::span<const simd_float4> sections) {
            return shaders.pipelines()
                .bind(pass, shaders.picture(flat, !sections.empty()), {.shown = shown})
                .and_then([&] { return viewport::bind_bytes(pass.encoder, std::as_bytes(std::span{&placed, 1UZ}), MTLRenderStageVertex, slot); })
                .and_then([&] { return viewport::bind_bytes(pass.encoder, std::as_bytes(std::span{&uniforms, 1UZ}), MTLRenderStageFragment, 0U); })
                .and_then([&] { return sections.empty() ? values::all() : viewport::bind_bytes(pass.encoder, std::as_bytes(sections), MTLRenderStageFragment, 1U); })
                .transform([&] {
                    [pass.encoder setVertexTexture:depth != nil ? depth : texture atIndex:0U];
                    [pass.encoder setFragmentTexture:texture atIndex:0U];
                    [pass.encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0U vertexCount:count];
                    pictured = depth == nil ? std::optional{source_of(picture, screen, area)} : std::nullopt;
                });
        };
        const auto uniforms_with = [&](std::span<const simd_float4> sections) {
            return Present_uniforms{
                .opacity = static_cast<float>(style.opacity) * picture.opacity * share,
                .flipped = 0U,
                .software_linear = unfiltered ? 1U : 0U,
                .sections = static_cast<std::uint32_t>(sections.size()),
                .half_plane =
                    {.start = {static_cast<float>(picture.edge_from.x), static_cast<float>(picture.edge_from.y)},
                        .end = {static_cast<float>(picture.edge_to.x), static_cast<float>(picture.edge_to.y)}},
                .clip = {static_cast<float>(across[0]), static_cast<float>(down[0]), static_cast<float>(across[1]), static_cast<float>(down[1])},
                .color = color_of(given, texture.pixelFormat, pass.format.colors[0])
            };
        };
        const auto lay = [&] {
            const simd_float2 first = clipped(view, ON_2dPoint{area.m_min});
            const simd_float2 last = clipped(view, ON_2dPoint{area.m_max});
            return submit(simd_float4{first.x, first.y, last.x, last.y}, 1U, 6U, uniforms_with({}), {});
        };
        const auto stand = [&](const ON_Xform& world_to_clip) {
            const auto sections = sections_of(pass.metadata, world_to_clip);
            const auto placed = projected_uniforms(picture, world_to_clip * model, depth != nil, uniforms_with(sections));
            return submit(placed, 0U, NSUInteger{6U} * placed.columns * placed.rows, placed.presentation, sections);
        };
        return flat ? lay() : values::present(pass.projection(), values::Rhino_error::invalid).and_then(stand);
    };
    const auto shade = [&](Shaders& shaders, const viewport::Pass& pass) {
        return ask_picture(reader, primitive, live, pipeline, pass, area).transform([&](const rhino_picture_frame& given) { return encode(shaders, pass, given); }).value_or(values::all());
    };
    const auto leave_out = [&] {
        ask_picture(reader, primitive, live, pipeline);
        return values::all();
    };
    const bool seen = picture.opacity > 0.0F && area.IsValid() && size.x > 0.0 && size.y > 0.0 && across.IsIncreasing() && down.IsIncreasing() && !port.IsDisjoint(flat ? cropped() : port);
    return seen ? draw_shaded(state, pipeline, shade) : leave_out();
}

}
