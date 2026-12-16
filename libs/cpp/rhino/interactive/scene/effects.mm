#include "rhino/interactive/scene/effects.hpp"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <dispatch/data.h>
#include <magic_enum/magic_enum_flags.hpp>
#include <simd/packed.h>
#include <simd/vector_types.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <iterator>
#include <memory>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/shading/primitives.h"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/formats.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/geometry.hpp"
#include "rhino/viewport/frames.h"

namespace rhino::interactive::scene {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Stage : std::uint8_t { vertex, fragment };

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::size_t inline_buffer_limit = 4096UZ;

// --- [MODELS] --------------------------------------------------------------------------

struct Pipeline_format {
    NSUInteger raster_sample_count;
    MTLPixelFormat color_pixel_format;
    MTLPixelFormat secondary_color_pixel_format;
    MTLPixelFormat depth_pixel_format;
    MTLPixelFormat stencil_pixel_format;
    MTLBlendFactor destination;

    auto operator==(const Pipeline_format&) const -> bool = default;
};

struct Pipeline_entry {
    __weak id<MTLFunction> vertex;
    __weak id<MTLFunction> fragment;
    id<MTLRenderPipelineState> state;
    Pipeline_format format;
};

struct Edge_pair {
    Stroke_vertex left;
    Stroke_vertex right;
};

struct Segment_span {
    simd_float4 start_clip;
    simd_float4 finish_clip;
    ON_Line line;
    double from;
    double to;
    double world_from;
    double world_to;
};

struct Inset_setup {
    ON_Viewport projection;
    ON_3dPoint center;
    ON_2dPoint point;
    double radius;
    std::reference_wrapper<const CRhinoViewport> source;
    std::reference_wrapper<const CDisplayPipelineAttributes> attributes;
    int side;
};

struct Inset_pixels {
    const BYTE* bytes;
    double scale;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto compiled_library(id<MTLDevice> device) -> id<MTLLibrary> {
    static constexpr auto archive = std::to_array<std::uint8_t>({
#embed EFFECTS_METALLIB
    });
    const dispatch_data_t data = dispatch_data_create(archive.data(), archive.size(), nullptr, nullptr);
    return data != nil ? [device newLibraryWithData:data error:nullptr] : nil;
}

auto depth_state_of(id<MTLDevice> device, MTLCompareFunction comparison) -> id<MTLDepthStencilState> {
    MTLDepthStencilDescriptor* const description = [MTLDepthStencilDescriptor new];
    description.depthCompareFunction = comparison;
    return [device newDepthStencilStateWithDescriptor:description];
}

auto packed(simd_float4 value) -> packed_float4 { return {value.x, value.y, value.z, value.w}; }

auto packed_point(const ON_3dPoint& point) -> packed_float3 { return {static_cast<float>(point.x), static_cast<float>(point.y), static_cast<float>(point.z)}; }

auto rgba(ON_Color color) -> simd_float4 {
    const auto alpha = static_cast<float>(1.0 - color.FractionAlpha());
    return simd_float4{static_cast<float>(color.FractionRed()), static_cast<float>(color.FractionGreen()), static_cast<float>(color.FractionBlue()), 1.0F} * alpha;
}

auto vector_of(const ON_3dPoint& point, double weight = 1.0) -> simd_float4 {
    return {static_cast<float>(point.x), static_cast<float>(point.y), static_cast<float>(point.z), static_cast<float>(weight)};
}

auto projected(const ON_Xform& clip, const ON_3dPoint& point) -> simd_float4 {
    const ON_4dPoint transformed = clip * ON_4dPoint{point};
    return {static_cast<float>(transformed.x), static_cast<float>(transformed.y), static_cast<float>(0.5 * (transformed.w - transformed.z)), static_cast<float>(transformed.w)};
}

auto clip_xform_of(const View& view) -> std::optional<ON_Xform> {
    ON_Xform clip;
    return view.viewport && view.viewport->GetXform(ON::world_cs, ON::clip_cs, clip) ? std::optional{clip} : std::nullopt;
}

auto screen_of(const View& view, ON_2dPoint at) -> simd_float2 {
    const auto& port = view.port;
    return {
        static_cast<float>((2.0 * (at.x - std::min(port.left, port.right)) / std::abs(port.Width())) - 1.0),
        static_cast<float>(1.0 - (2.0 * (at.y - std::min(port.top, port.bottom)) / std::abs(port.Height())))
    };
}

auto bind_bytes(id<MTLRenderCommandEncoder> encoder, Stage stage, std::span<const std::byte> bytes, NSUInteger index) -> bool {
    const auto attach_inline = [&] {
        switch (stage) {
        case Stage::vertex:
            [encoder setVertexBytes:bytes.data() length:bytes.size() atIndex:index];
            return true;
        case Stage::fragment:
            [encoder setFragmentBytes:bytes.data() length:bytes.size() atIndex:index];
            return true;
        }
    };
    const auto attach_buffer = [&](id<MTLBuffer> buffer) {
        switch (stage) {
        case Stage::vertex:
            [encoder setVertexBuffer:buffer offset:0U atIndex:index];
            return true;
        case Stage::fragment:
            [encoder setFragmentBuffer:buffer offset:0U atIndex:index];
            return true;
        }
    };
    const auto allocated = [&] {
        const id<MTLBuffer> buffer = [encoder.device newBufferWithBytes:bytes.data() length:bytes.size() options:MTLResourceStorageModeShared];
        return buffer != nil && attach_buffer(buffer);
    };
    return bytes.empty() ? attach_buffer(nil) : bytes.size() <= inline_buffer_limit ? attach_inline() : allocated();
}

}

// --- [SERVICES] ------------------------------------------------------------------------

struct Shaders {
    id<MTLDevice> device;
    id<MTLLibrary> library;
    id<MTLFunction> project;
    id<MTLFunction> stroke;
    id<MTLFunction> ink;
    id<MTLFunction> gradient;
    id<MTLFunction> scatter;
    id<MTLFunction> dust;
    id<MTLFunction> magnified;
    id<MTLDepthStencilState> depth_always;
    id<MTLDepthStencilState> depth_less_equal;
    std::vector<Pipeline_entry> pipelines{};

    explicit Shaders(id<MTLDevice> target)
        : device{target},
          library{compiled_library(target)},
          project{[library newFunctionWithName:@"project"]},
          stroke{[library newFunctionWithName:@"stroke"]},
          ink{[library newFunctionWithName:@"ink"]},
          gradient{[library newFunctionWithName:@"gradient"]},
          scatter{[library newFunctionWithName:@"scatter"]},
          dust{[library newFunctionWithName:@"dust"]},
          magnified{[library newFunctionWithName:@"magnified"]},
          depth_always{depth_state_of(target, MTLCompareFunctionAlways)},
          depth_less_equal{depth_state_of(target, MTLCompareFunctionLessEqual)} {}
};

namespace {

struct Render_pass {
    id<MTLDevice> device;
    id<MTLRenderCommandEncoder> encoder;
    std::reference_wrapper<Shaders> shaders;
    rhino_frame frame;

    auto bound(id<MTLFunction> vertex, id<MTLFunction> fragment, MTLBlendFactor destination, id<MTLDepthStencilState> depth) const -> std::optional<id<MTLRenderCommandEncoder>> {
        const auto resolve = [&]() -> std::optional<id<MTLRenderCommandEncoder>> {
            const Pipeline_format format{
                .raster_sample_count = frame.raster_sample_count,
                .color_pixel_format = static_cast<MTLPixelFormat>(frame.color_pixel_formats[0]),
                .secondary_color_pixel_format = static_cast<MTLPixelFormat>(frame.color_pixel_formats[1]),
                .depth_pixel_format = static_cast<MTLPixelFormat>(frame.depth_pixel_format),
                .stencil_pixel_format = static_cast<MTLPixelFormat>(frame.stencil_pixel_format),
                .destination = destination
            };
            auto& entries = shaders.get().pipelines;
            std::erase_if(entries, [](const Pipeline_entry& entry) { return entry.vertex == nil || entry.fragment == nil; });
            const auto found = std::ranges::find_if(entries, [&](const Pipeline_entry& entry) { return entry.vertex == vertex && entry.fragment == fragment && entry.format == format; });
            const auto build_state = [&]() -> id<MTLRenderPipelineState> {
                MTLRenderPipelineDescriptor* const description = [MTLRenderPipelineDescriptor new];
                description.vertexFunction = vertex;
                description.fragmentFunction = fragment;
                description.rasterSampleCount = format.raster_sample_count;
                description.depthAttachmentPixelFormat = format.depth_pixel_format;
                description.stencilAttachmentPixelFormat = format.stencil_pixel_format;
                description.colorAttachments[1].pixelFormat = format.secondary_color_pixel_format;
                description.colorAttachments[1].writeMask = MTLColorWriteMaskNone;
                MTLRenderPipelineColorAttachmentDescriptor* const color = description.colorAttachments[0];
                color.pixelFormat = format.color_pixel_format;
                color.writeMask = MTLColorWriteMaskAll;
                color.blendingEnabled = YES;
                color.destinationRGBBlendFactor = format.destination;
                color.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
                const id<MTLRenderPipelineState> built = [device newRenderPipelineStateWithDescriptor:description error:nullptr];
                std::ranges::for_each(std::span{&built, 1U}.first(built != nil ? 1UZ : 0UZ),
                    [&](id<MTLRenderPipelineState> ready) { entries.push_back(Pipeline_entry{.vertex = vertex, .fragment = fragment, .state = ready, .format = format}); });
                return built;
            };
            const id<MTLRenderPipelineState> program = found != entries.end() ? found->state : build_state();
            const auto activate = [&]() -> std::optional<id<MTLRenderCommandEncoder>> {
                [encoder setRenderPipelineState:program];
                [encoder setDepthStencilState:depth];
                [encoder setCullMode:MTLCullModeNone];
                return encoder;
            };
            return program != nil ? activate() : std::nullopt;
        };
        return vertex != nil && fragment != nil && depth != nil && fragment.device == device ? resolve() : std::nullopt;
    }
};

auto render_pass_of(Scene& state, CRhinoDisplayPipeline& pipeline) -> std::optional<Render_pass> {
    rhino_frame frame{};
    const bool ready = rhino_frame_read(&pipeline, ON_ZERO_TOLERANCE, &frame) == rhino_status_done && frame.render_encoder != nullptr && frame.device != nullptr;
    const auto make_pass = [&]() -> std::optional<Render_pass> {
        const auto device = (__bridge id<MTLDevice>)frame.device;
        const auto encoder = (__bridge id<MTLRenderCommandEncoder>)frame.render_encoder;
        Shaders& shaders = state.shaders && state.shaders->device == device ? *state.shaders : *(state.shaders = std::make_shared<Shaders>(device));
        return Render_pass{.device = device, .encoder = encoder, .shaders = shaders, .frame = frame};
    };
    return ready ? make_pass() : std::nullopt;
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto draw_effect(Scene& state, const Reader& reader, const rhino_field& field, const Look& look, const View& view, CRhinoDisplayPipeline& pipeline) -> void {
    std::ranges::for_each(clip_xform_of(view), [&](const ON_Xform& clip) {
        const ON_Plane plane = *values::plane_of(field.plane);
        const auto corner = [&](double across, double up) {
            const ON_3dPoint world = pipeline.ModelTransform() * plane.PointAt(across, up);
            return Surface_vertex{.clip = packed(projected(clip, world)), .world = packed_point(world), .plane = {static_cast<float>(across), static_cast<float>(up)}};
        };
        const std::array corners{corner(field.left, field.bottom), corner(field.right, field.bottom), corner(field.left, field.top), corner(field.right, field.top)};
        const auto hand = reader.list().interaction.pointer.and_then([&](ON_2dPoint at) -> std::optional<ON_3dPoint> {
            ON_Line ray;
            ON_Plane surface = plane;
            double hit_parameter{};
            return surface.Transform(pipeline.ModelTransform()) && view.viewport->GetFrustumLine(at.x, at.y, ray) && ON_Intersect(ray, surface, &hit_parameter)
                       ? std::optional{ray.PointAt(hit_parameter)}
                       : std::nullopt;
        });
        const simd_float4 pointer = vector_of(hand.value_or(ON_3dPoint::Origin), hand ? 1.0 : 0.0);
        const simd_float4 tint = rgba(with_opacity(look.fill, look.opacity));
        const auto scalars = slice(reader.rows().scalars, field.scalars)
                             | std::views::transform([&](const rhino_scalar& scalar) { return static_cast<float>(evaluate(reader, scalar)); })
                             | std::ranges::to<std::vector>();
        const auto ready = render_pass_of(state, pipeline)
                               .and_then([&](const Render_pass& pass) {
                                   return pass.bound(pass.shaders.get().project, (__bridge id<MTLFunction>)field.program, MTLBlendFactorOneMinusSourceAlpha, pass.shaders.get().depth_less_equal);
                               })
                               .and_then([&](id<MTLRenderCommandEncoder> encoder) -> std::optional<id<MTLRenderCommandEncoder>> {
                                   return bind_bytes(encoder, Stage::fragment, std::as_bytes(std::span{scalars}), 1U) ? std::optional{encoder} : std::nullopt;
                               });
        std::ranges::for_each(ready, [&](id<MTLRenderCommandEncoder> encoder) {
            [encoder setVertexBytes:corners.data() length:sizeof(corners) atIndex:0U];
            [encoder setFragmentBytes:&pointer length:sizeof(pointer) atIndex:0U];
            [encoder setFragmentBytes:&tint length:sizeof(tint) atIndex:2U];
            [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0U vertexCount:corners.size()];
        });
    });
}

auto draw_effect(Scene& state, const Reader& reader, const rhino_burst& burst, const Look& look, const View& view, CRhinoDisplayPipeline& pipeline) -> void {
    const auto& starts = reader.list().bursts;
    const auto start = starts.find(burst.seed);
    const auto progress = start != starts.end() && !reader.evaluation().complete && reader.evaluation().frame && burst.count > 0U
                              ? std::optional{static_cast<float>(Clock::elapsed(start->second, reader.evaluation().frame->at) / burst.span)}
                              : std::nullopt;
    const auto active = progress.and_then([](float elapsed) { return elapsed < 1.0F ? std::optional{elapsed} : std::nullopt; });
    std::ranges::for_each(active, [&](float elapsed) {
        const ON_2dPoint origin{view.device * pipeline.ModelTransform() * place_of(reader, burst.at)};
        const simd_float2 center = screen_of(view, origin);
        const double radius = std::max(look.extent, look.width) * look.dpi;
        const simd_float2 extent = screen_of(view, origin + ON_2dVector{radius, -radius}) - center;
        const Burst_uniforms uniforms{.center = center, .extent = extent, .seed = burst.seed, .progress = elapsed};
        const simd_float4 color = rgba(with_opacity(look.stroke, look.opacity * (1.0 - double{elapsed})));
        const auto ready = render_pass_of(state, pipeline).and_then([](const Render_pass& pass) {
            const Shaders& shaders = pass.shaders.get();
            return pass.bound(shaders.scatter, shaders.dust, MTLBlendFactorOneMinusSourceAlpha, shaders.depth_always);
        });
        std::ranges::for_each(ready, [&](id<MTLRenderCommandEncoder> encoder) {
            [encoder setVertexBytes:&uniforms length:sizeof(uniforms) atIndex:0U];
            [encoder setFragmentBytes:&color length:sizeof(color) atIndex:0U];
            [encoder drawPrimitives:MTLPrimitiveTypePoint vertexStart:0U vertexCount:burst.count];
        });
    });
}

auto draw_effect(Scene& state, const Reader& reader, const rhino_inset& inset, const Look& look, const View& view, CRhinoDisplayPipeline& pipeline) -> void {
    const auto setup = [&]() -> std::optional<Inset_setup> {
        const double radius = evaluate(reader, inset.radius) * look.dpi;
        const double zoom = evaluate(reader, inset.zoom);
        const CRhinoViewport* const source = pipeline.GetRhinoVP();
        const CDisplayPipelineAttributes* const attributes = pipeline.DisplayAttrs();
        const bool valid = source != nullptr && attributes != nullptr && view.viewport && !pipeline.IsCloned() && zoom > 0.0 && radius >= 1.0 && std::isfinite(radius + zoom);
        const auto framed = [&]() -> std::optional<Inset_setup> {
            const ON_3dPoint center = pipeline.ModelTransform() * place_of(reader, inset.center);
            const ON_2dPoint point{view.device * center};
            const double half = radius / zoom;
            const int side = ON_Round(2.0 * radius);
            ON_Viewport projection = *view.viewport;
            const bool zoomed = side >= 1 && projection.ZoomToScreenRect(ON_Round(point.x - half), ON_Round(point.y - half), ON_Round(point.x + half), ON_Round(point.y + half))
                                && projection.SetFrustumAspect(1.0) && projection.SetScreenPort(0, side, side, 0);
            return zoomed ? std::optional{Inset_setup{.projection = projection, .center = center, .point = point, .radius = radius, .source = *source, .attributes = *attributes, .side = side}}
                          : std::nullopt;
        };
        return valid ? framed() : std::nullopt;
    }();
    std::ranges::for_each(setup, [&](const Inset_setup& target) {
        CRhinoViewport port;
        port.CopyFrom(target.source.get(), false, true);
        CRhinoDib bitmap{target.side, target.side, 32};
        const auto captured = [&]() -> std::optional<Inset_pixels> {
            const std::unique_ptr<CRhinoDisplayPipeline> copy{port.SetVP(target.projection, BOOL32{1}, BOOL32{0}) ? pipeline.ClonePipeline(port) : nullptr};
            double scale{};
            const auto* const pixels = copy && copy->DrawToDib(bitmap, target.side, target.side, target.attributes.get()) ? bitmap.FindDIBBits(CRhinoDib::ComponentOrders::BGRA) : nullptr;
            return pixels != nullptr && target.projection.GetWorldToScreenScale(target.center, &scale) && scale > 0.0 ? std::optional{Inset_pixels{.bytes = pixels, .scale = scale}} : std::nullopt;
        }();
        const auto labeled = captured.and_then([&](const Inset_pixels& sampled) -> std::optional<double> {
            const double unit = std::pow(10.0, std::floor(std::log10(target.radius / sampled.scale)));
            const double length = unit * (5.0 * unit * sampled.scale <= target.radius ? 5.0 : 2.0 * unit * sampled.scale <= target.radius ? 2.0 : 1.0);
            const auto side_extent = static_cast<double>(target.side);
            const Inset_uniforms uniforms{
                .ink = rgba(with_opacity(look.ink, look.opacity)),
                .bar_center = {0.5F, 0.8F},
                .bar_half_width = static_cast<float>(0.5 * length * sampled.scale / side_extent),
                .bar_half_thickness = static_cast<float>(look.dpi / side_extent)
            };
            const auto corner = [&](float across, float down) {
                const simd_float2 xy = screen_of(view, target.point + target.radius * ON_2dVector{(2.0 * double{across}) - 1.0, (2.0 * double{down}) - 1.0});
                return Surface_vertex{.clip = {xy.x, xy.y, 0.0F, 1.0F}, .world = {}, .plane = {across, down}};
            };
            const std::array corners{corner(0.0F, 0.0F), corner(1.0F, 0.0F), corner(0.0F, 1.0F), corner(1.0F, 1.0F)};
            const auto pixels_wide = static_cast<NSUInteger>(target.side);
            const bool drawn = render_pass_of(state, pipeline)
                                   .and_then([&](const Render_pass& pass) -> std::optional<id<MTLRenderCommandEncoder>> {
                                       MTLTextureDescriptor* const description = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                                                                    width:pixels_wide
                                                                                                                                   height:pixels_wide
                                                                                                                                mipmapped:NO];
                                       description.storageMode = MTLStorageModeShared;
                                       const id<MTLTexture> image = [pass.device newTextureWithDescriptor:description];
                                       const Shaders& shaders = pass.shaders.get();
                                       const auto encoded = image != nil ? pass.bound(shaders.project, shaders.magnified, MTLBlendFactorOneMinusSourceAlpha, shaders.depth_always) : std::nullopt;
                                       std::ranges::for_each(encoded, [&](id<MTLRenderCommandEncoder> encoder) {
                                           [image replaceRegion:MTLRegionMake2D(0U, 0U, pixels_wide, pixels_wide) mipmapLevel:0U withBytes:sampled.bytes bytesPerRow:bitmap.ScanWidth()];
                                           [encoder setVertexBytes:corners.data() length:sizeof(corners) atIndex:0U];
                                           [encoder setFragmentTexture:image atIndex:0U];
                                           [encoder setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:0U];
                                           [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0U vertexCount:corners.size()];
                                       });
                                       return encoded;
                                   })
                                   .has_value();
            return drawn ? std::optional{length} : std::nullopt;
        });
        std::ranges::for_each(labeled, [&](double length) {
            const ON_wString label = format(reader.rows(),
                rhino_format{.factor = 1.0, .items = {}, .pieces = {}, .suffix = {}, .unset = {}, .digits = -1, .dimension = 1, .kind = rhino_format_kind_length, .angle = {}, .reserved = {}},
                length,
                view.document);
            pipeline.DrawString(label.Array(), look.ink, target.point + ON_2dVector{0.0, (0.6 * target.radius) - (look.font_size * look.dpi)}, true, ON_Round(look.font_size * look.dpi));
        });
    });
}

auto draw_stroke(Scene& state,
    std::span<const ON_Line> lines,
    ON_Interval fraction,
    ON_Color color,
    const Look& look,
    std::optional<const Primitive_cache::Gradient&> gradient,
    const View& view,
    CRhinoDisplayPipeline& pipeline) -> bool {
    const auto render = [&](const ON_Xform& clip) -> bool {
        const auto port_width = static_cast<double>(std::abs(view.port.Width()));
        const auto port_height = static_cast<double>(std::abs(view.port.Height()));
        const ON_Xform model = pipeline.ModelTransform();
        const ON_Xform screen = view.device * model;
        const ON_Xform projected_model = clip * model;
        const auto screen_length = [&](const ON_Line& line) { return ON_2dPoint{screen * line.from}.DistanceTo(ON_2dPoint{screen * line.to}); };
        const auto world_length = [](const ON_Line& line) { return line.Length(); };
        std::vector<double> stations(lines.size() + 1U);
        std::transform_inclusive_scan(lines.begin(), lines.end(), std::next(stations.begin()), std::plus{}, screen_length, 0.0);
        std::vector<double> arc_lengths(lines.size() + 1U);
        std::transform_inclusive_scan(lines.begin(), lines.end(), std::next(arc_lengths.begin()), std::plus{}, world_length, 0.0);
        const double total_screen = stations.back();
        const double total_world = arc_lengths.back();
        const auto emit = [&]() -> bool {
            const rhino_style& style = look.row;
            const bool additive = magic_enum::enum_flags_test(style.flags, rhino_style_flags_add);
            const bool taper = magic_enum::enum_flags_test(style.flags, rhino_style_flags_taper);
            const auto breadth = [&](double at) {
                const auto mid = double{style.taper_position};
                return !taper       ? look.width
                       : at < mid   ? std::lerp(look.width, static_cast<double>(style.taper_thickness), at / mid)
                       : mid == 1.0 ? static_cast<double>(style.taper_thickness)
                                    : std::lerp(static_cast<double>(style.taper_thickness), static_cast<double>(style.end_thickness), (at - mid) / (1.0 - mid));
            };
            const bool radial = gradient && gradient->type == ON_GradientType::Radial && gradient->from.IsValid() && gradient->to.IsValid() && gradient->from != gradient->to;
            const bool linear = gradient && gradient->type == ON_GradientType::Linear;
            const bool has_gradient = (linear || radial) && gradient->stops.Count() > 0;
            const double radial_span = radial ? (gradient->to - gradient->from).Length() : 1.0;
            const auto dash = static_cast<float>(look.dash_on * look.dpi);
            const auto cycle = dash > 0.0F && look.dash_off > 0.0 ? dash + static_cast<float>(look.dash_off * look.dpi) : 0.0F;
            const auto gradient_coord = [&](const ON_3dPoint& point, double world_at) -> packed_float3 {
                const auto radial_offset = [&] {
                    const ON_3dVector delta = (point - gradient->from) / radial_span;
                    return packed_float3{static_cast<float>(delta.x), static_cast<float>(delta.y), static_cast<float>(delta.z)};
                };
                const auto linear_offset = [&] {
                    const double along = total_world > 0.0 && std::isfinite(total_world) ? std::lerp(fraction.Min(), fraction.Max(), world_at / total_world) : fraction.Min();
                    return packed_float3{static_cast<float>(along), 0.0F, 0.0F};
                };
                return !has_gradient ? packed_float3{0.0F, 0.0F, 0.0F} : radial ? radial_offset() : linear_offset();
            };
            std::vector<Stroke_vertex> vertices;
            vertices.reserve(6U * lines.size());
            const double peak = double{style.taper_position} * total_screen;
            std::ranges::for_each(
                std::views::zip(lines, stations | std::views::pairwise, arc_lengths | std::views::pairwise) | std::views::transform([&](const auto& item) -> std::optional<Segment_span> {
                    const auto& [line, screen_span, world_span] = item;
                    const auto& [from, to] = screen_span;
                    const auto& [world_from, world_to] = world_span;
                    const simd_float4 start_clip = projected(projected_model, line.from);
                    const simd_float4 finish_clip = projected(projected_model, line.to);
                    return to > from && start_clip.w > 0.0F && finish_clip.w > 0.0F
                               ? std::optional{Segment_span{.start_clip = start_clip, .finish_clip = finish_clip, .line = line, .from = from, .to = to, .world_from = world_from, .world_to = world_to}}
                               : std::nullopt;
                }) | std::views::join,
                [&](const Segment_span& segment) {
                    const ON_2dVector along = (ON_2dPoint{screen * segment.line.to} - ON_2dPoint{screen * segment.line.from}) / (segment.to - segment.from);
                    const auto edge = [&](const ON_3dPoint& point, simd_float4 clip_point, double screen_at, double world_at) {
                        const auto width = static_cast<float>(breadth(screen_at / total_screen) * look.dpi);
                        const simd_float4 offset = width * clip_point.w * simd_float4{static_cast<float>(along.y / port_width), static_cast<float>(along.x / port_height), 0.0F, 0.0F};
                        const packed_float3 coord = gradient_coord(point, world_at);
                        const auto distance = static_cast<float>(screen_at);
                        return Edge_pair{
                            .left = Stroke_vertex{.clip = clip_point - offset, .coord = coord, .distance = distance},
                            .right = Stroke_vertex{.clip = clip_point + offset, .coord = coord, .distance = distance}
                        };
                    };
                    const Edge_pair start = edge(segment.line.from, segment.start_clip, segment.from, segment.world_from);
                    const Edge_pair finish = edge(segment.line.to, segment.finish_clip, segment.to, segment.world_to);
                    const auto split = [&] {
                        const double blend = (peak - segment.from) / (segment.to - segment.from);
                        const double weight = blend * double{segment.start_clip.w};
                        const double denom = weight + ((1.0 - blend) * double{segment.finish_clip.w});
                        const double line_at = denom == 0.0 ? blend : weight / denom;
                        const ON_3dPoint mid_point = segment.line.PointAt(line_at);
                        const Edge_pair middle = edge(mid_point, projected(projected_model, mid_point), peak, std::lerp(segment.world_from, segment.world_to, line_at));
                        return std::array{
                            start.left, start.right, middle.left, start.right, middle.right, middle.left, middle.left, middle.right, finish.left, middle.right, finish.right, finish.left
                        };
                    };
                    const auto whole = [&] { return std::array{start.left, start.right, finish.left, start.right, finish.right, finish.left}; };
                    taper&& segment.from < peak&& peak < segment.to ? vertices.append_range(split()) : vertices.append_range(whole());
                });
            const Stroke_uniforms uniforms{
                .color = packed(rgba(color)),
                .dash_on = dash,
                .dash_cycle = cycle,
                .repeat = has_gradient ? static_cast<float>(gradient->repeat) : 1.0F,
                .stop_count = has_gradient ? gradient->stops.UnsignedCount() : 0U,
                .mode = radial ? Gradient_mode::radial : Gradient_mode::linear
            };
            const auto encode_stroke = [&](const Render_pass& pass) -> bool {
                const Shaders& shaders = pass.shaders.get();
                const MTLBlendFactor destination = additive ? MTLBlendFactorOne : MTLBlendFactorOneMinusSourceAlpha;
                const id<MTLDepthStencilState> depth = pipeline.DepthMode() == DM_ALWAYS_IN_FRONT ? shaders.depth_always : shaders.depth_less_equal;
                const id<MTLFunction> fragment = has_gradient ? shaders.gradient : shaders.ink;
                const auto attach_fragment = [&](id<MTLRenderCommandEncoder> encoder) -> bool {
                    const auto attach_gradient = [&] {
                        const auto stops = std::span{gradient->stops} | std::views::transform([&look](const ON_ColorStop& stop) {
                            return Gradient_stop{.color = packed(rgba(with_opacity(stop.m_color, look.opacity))), .position = static_cast<float>(stop.m_position)};
                        }) | std::ranges::to<std::vector>();
                        const auto bind_uniforms = [&] {
                            [encoder setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:1U];
                            return true;
                        };
                        return bind_bytes(encoder, Stage::fragment, std::as_bytes(std::span{stops}), 0U) && bind_uniforms();
                    };
                    const auto attach_solid = [&] {
                        [encoder setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:0U];
                        return true;
                    };
                    return has_gradient ? attach_gradient() : attach_solid();
                };
                return pass.bound(shaders.stroke, fragment, destination, depth)
                    .and_then([&](id<MTLRenderCommandEncoder> encoder) -> std::optional<id<MTLRenderCommandEncoder>> {
                        return bind_bytes(encoder, Stage::vertex, std::as_bytes(std::span{vertices}), 0U) && attach_fragment(encoder) ? std::optional{encoder} : std::nullopt;
                    })
                    .transform([&](id<MTLRenderCommandEncoder> encoder) {
                        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0U vertexCount:vertices.size()];
                        return true;
                    })
                    .value_or(false);
            };
            return !vertices.empty() && render_pass_of(state, pipeline).transform(encode_stroke).value_or(false);
        };
        return total_screen > 0.0 && std::isfinite(total_screen) && port_width > 0.0 && port_height > 0.0 && emit();
    };
    return !lines.empty() && clip_xform_of(view).transform(render).value_or(false);
}

}
