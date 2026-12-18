#include "rhino/interactive/scene/effects.hpp"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <boost/scope/scope_exit.hpp>
#include <dispatch/data.h>
#include <magic_enum/magic_enum_flags.hpp>
#include <simd/packed.h>
#include <simd/vector_types.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <variant>
#include <vector>

#include "graphics/shading/primitives.h"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/formats.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/screens.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/geometry.hpp"
#include "rhino/values/host.hpp"
#include "rhino/viewport/frames.h"

namespace rhino::interactive::scene {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Stage : std::uint8_t { vertex, fragment };

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::size_t inline_buffer_limit = 4096UZ;

constexpr auto skip = [] static noexcept {};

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

struct Station {
    simd_float4 clip;
    ON_3dPoint point;
    ON_2dPoint screen;
    double distance;
    double length;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto depth_state_of(id<MTLDevice> device, MTLCompareFunction comparison) -> id<MTLDepthStencilState> {
    MTLDepthStencilDescriptor* const description = [MTLDepthStencilDescriptor new];
    description.depthCompareFunction = comparison;
    return [device newDepthStencilStateWithDescriptor:description];
}

auto packed(simd_float4 value) -> packed_float4 { return {value.x, value.y, value.z, value.w}; }

auto packed_point(const ON_3dPoint& point) -> packed_float3 { return {.x = static_cast<float>(point.x), .y = static_cast<float>(point.y), .z = static_cast<float>(point.z)}; }

auto rgba(ON_Color color) -> simd_float4 {
    const auto alpha = static_cast<float>(1.0 - color.FractionAlpha());
    return simd_float4{static_cast<float>(color.FractionRed()), static_cast<float>(color.FractionGreen()), static_cast<float>(color.FractionBlue()), 1.0F} * alpha;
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

struct Capture {
    std::unique_ptr<CRhinoViewport> port{};
    std::unique_ptr<CRhinoDisplayPipeline> pipeline{};
    std::unique_ptr<CRhinoDib> bitmap{};
    id<MTLTexture> texture{};
    rhino_handle image{};
    ON_SHA1_Hash projection{};
    std::uint64_t definition{};
    unsigned int changes{};
    unsigned int frame{};

    auto upload(id<MTLDevice> device, MTLPixelFormat format, int width, int height, NSUInteger stride, std::span<const std::byte> bytes) -> id<MTLTexture> {
        MTLTextureDescriptor* const description = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                                                                                     width:static_cast<NSUInteger>(width)
                                                                                                    height:static_cast<NSUInteger>(height)
                                                                                                 mipmapped:NO];
        description.storageMode = MTLStorageModeShared;
        description.usage = MTLTextureUsageShaderRead;
        texture = [device newTextureWithDescriptor:description];
        [texture replaceRegion:MTLRegionMake2D(0U, 0U, description.width, description.height) mipmapLevel:0U withBytes:bytes.data() bytesPerRow:stride];
        return texture;
    }

    auto pixels(id<MTLDevice> device, const viewport::Bitmap& picture, rhino_handle handle) -> id<MTLTexture> {
        const auto format = [](CRhinoDisplayEngine::PixelFormat layout) static {
            switch (layout) {
            case CRhinoDisplayEngine::PixelFormat::RGBA32F:
                return MTLPixelFormatRGBA32Float;
            case CRhinoDisplayEngine::PixelFormat::RGBA16F:
                return MTLPixelFormatRGBA16Float;
            case CRhinoDisplayEngine::PixelFormat::RGBA8:
                return MTLPixelFormatRGBA8Unorm;
            case CRhinoDisplayEngine::PixelFormat::BGRA8:
                return MTLPixelFormatBGRA8Unorm;
            }
        };
        const auto load = [&] {
            image = handle;
            return upload(device, format(picture.format), picture.width, picture.height, static_cast<NSUInteger>(picture.row_stride), picture.pixels);
        };
        return image == handle && texture.device == device ? texture : load();
    }

    auto model(const Reader& reader, const rhino_inset& inset, CRhinoDisplayPipeline& parent, const ON_3dPoint& center, double scale, int side) -> id<MTLTexture> {
        const auto target = std::bit_cast<ON_UUID>(inset.viewport);
        const CRhinoViewport* const source = ON_UuidIsNil(target) ? parent.GetRhinoVP() : CRhinoViewport::FromViewportId(target);
        const auto& current = reader.evaluation().frame;
        const bool available =
            source != nullptr && current && current->view.viewport && current->view.document && source->DocumentRuntimeSerialNumber() == current->view.document->RuntimeSerialNumber();
        const auto framed = [&] -> std::optional<ON_Viewport> {
            ON_Viewport camera = ON_UuidIsNil(target) ? *current->view.viewport : source->VP();
            const ON_3dVector offset = center - camera.CameraLocation();
            const double depth = -(offset * camera.CameraZ());
            const double ratio = camera.IsPerspectiveProjection() ? (depth > 0.0 ? camera.FrustumNear() / depth : 0.0) : 1.0;
            const double x = ratio * (offset * camera.CameraX());
            const double y = ratio * (offset * camera.CameraY());
            const double half = 0.5 * side * ratio / scale;
            double horizontal{};
            double vertical{};
            camera.GetViewScale(&horizontal, &vertical);
            const double extent = half * std::abs(horizontal);
            camera.UnlockFrustumSymmetry();
            return ON_IsValidPositiveNumber(extent) && camera.SetFrustum(x - extent, x + extent, y - extent, y + extent, camera.FrustumNear(), camera.FrustumFar())
                           && camera.SetScreenPort(0, side, side, 0)
                       ? std::optional{camera}
                       : std::nullopt;
        };
        const auto render = [&](const ON_Viewport& camera) -> id<MTLTexture> {
            const auto mode = std::bit_cast<ON_UUID>(inset.mode);
            const ON_UUID display = ON_UuidIsNil(mode) && !ON_UuidIsNil(target) ? source->View().m_display_mode_id : mode;
            const auto* const attributes = ON_UuidIsNil(display) ? parent.DisplayAttrs() : CRhinoDisplayAttrsMgr::FindDisplayAttrs(display);
            const auto hash = camera.ViewProjectionContentHash();
            const bool same = pipeline && pipeline->ClonedFrom() == parent.RuntimeSerialNumber();
            const auto* const channel = parent.ChannelAttrs();
            const bool fresh = same && texture.device == parent.GetMetalDevice() && image == rhino_handle{} && projection == hash && definition == reader.list().defined
                               && changes == source->ChangeCounter() && (frame == current->serial || (channel && !channel->m_bFramebufferCleared));
            const auto draw = [&](const ObjectArray& objects) -> id<MTLTexture> {
                CRhinoViewport& destination = port ? *port : *(port = std::make_unique<CRhinoViewport>());
                destination.CopyFrom(*source, false, true);
                const auto sectioned = [&] {
                    const auto points = places_of(reader, inset.section);
                    ON_Plane plane{points.front(), ON_3dVector{points.back()}};
                    const auto clipped = [&] {
                        ON_ClippingPlaneInfo clip;
                        clip.m_plane_equation = plane.plane_equation;
                        clip.m_plane_id = destination.ViewportId();
                        clip.m_bEnabled = true;
                        ON_3dmView section = destination.View();
                        section.m_clipping_planes.Append(clip);
                        destination.SetView(section);
                        return true;
                    };
                    return plane.Transform(parent.ModelTransform()) && plane.IsValid() && clipped();
                };
                const auto raster = [&] -> id<MTLTexture> {
                    auto* const copy = same ? pipeline.get() : (pipeline = std::unique_ptr<CRhinoDisplayPipeline>{parent.ClonePipeline(destination)}).get();
                    CRhinoDib& buffer = bitmap && bitmap->Width() == side ? *bitmap : *(bitmap = std::make_unique<CRhinoDib>(side, side, 32));
                    CDisplayPipelineAttributes style{*attributes};
                    style.m_bDisableConduits = true;
                    const auto sample = [&](CRhinoDisplayPipeline& cloned) {
                        cloned.SetCustomDrawList(objects);
                        const auto restore = boost::scope::make_scope_exit([&cloned] noexcept { values::contain([&cloned] { cloned.SetCustomDrawList(ObjectArray{}); }); });
                        return values::require(cloned.DrawToDib(buffer, side, side, style), values::Rhino_error::failed).and_then([&] {
                            return values::elements_of(buffer.FindDIBBits(CRhinoDib::ComponentOrders::BGRA), std::size_t{buffer.ScanWidth()} * static_cast<std::size_t>(side));
                        });
                    };
                    const auto store = [&](std::span<const BYTE> bytes) {
                        image = {};
                        projection = hash;
                        definition = reader.list().defined;
                        changes = source->ChangeCounter();
                        frame = current->serial;
                        return upload(parent.GetMetalDevice(), MTLPixelFormatBGRA8Unorm, side, side, buffer.ScanWidth(), std::as_bytes(bytes));
                    };
                    return values::present(copy, values::Rhino_error::missing).and_then(sample).transform(store).value_or(nil);
                };
                return (inset.section.count == 0U || sectioned()) && destination.SetVP(camera, BOOL32{1}, BOOL32{0}) ? raster() : nil;
            };
            const auto capture = [&] {
                const unsigned int document = source->DocumentRuntimeSerialNumber();
                return values::traverse(
                    slice(reader.rows().objects, inset.objects), [document](ON_UUID object) { return values::present(CRhinoObject::FromId(document, object), values::Rhino_error::missing); })
                    .and_then([](const auto& found) { return values::simple_array_of(found, [](const CRhinoObject& object) -> const CRhinoObject* { return &object; }); })
                    .transform(draw)
                    .value_or(nil);
            };
            return !attributes ? nil : fresh ? texture : capture();
        };
        return available ? framed().transform(render).value_or(nil) : nil;
    }
};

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
          library{[target] -> id<MTLLibrary> {
              static constexpr auto archive = std::to_array<std::uint8_t>({
#embed EFFECTS_METALLIB
              });
              const dispatch_data_t data = dispatch_data_create(archive.data(), archive.size(), nullptr, nullptr);
              return data != nil ? [target newLibraryWithData:data error:nullptr] : nil;
          }()},
          project{[library newFunctionWithName:@"project"]},
          stroke{[library newFunctionWithName:@"stroke"]},
          ink{[library newFunctionWithName:@"ink"]},
          gradient{[library newFunctionWithName:@"gradient"]},
          scatter{[library newFunctionWithName:@"scatter"]},
          dust{[library newFunctionWithName:@"dust"]},
          magnified{[library newFunctionWithName:@"magnified"]},
          depth_always{depth_state_of(target, MTLCompareFunctionAlways)},
          depth_less_equal{depth_state_of(target, MTLCompareFunctionLessEqual)} {
    }
};

namespace {

struct Render_pass {
    id<MTLDevice> device;
    id<MTLRenderCommandEncoder> encoder;
    std::reference_wrapper<Shaders> shaders;
    id<MTLDepthStencilState> depth;
    rhino_frame frame;

    auto bound(id<MTLFunction> vertex, id<MTLFunction> fragment, MTLBlendFactor destination, id<MTLDepthStencilState> depth_state) const -> std::optional<id<MTLRenderCommandEncoder>> {
        const auto resolve = [&] -> std::optional<id<MTLRenderCommandEncoder>> {
            const Pipeline_format format{
                .raster_sample_count = frame.raster_sample_count,
                .color_pixel_format = static_cast<MTLPixelFormat>(frame.color_pixel_formats[0]),
                .secondary_color_pixel_format = static_cast<MTLPixelFormat>(frame.color_pixel_formats[1]),
                .depth_pixel_format = static_cast<MTLPixelFormat>(frame.depth_pixel_format),
                .stencil_pixel_format = static_cast<MTLPixelFormat>(frame.stencil_pixel_format),
                .destination = destination
            };
            auto& entries = shaders.get().pipelines;
            const auto found = std::ranges::find_if(entries, [&](const Pipeline_entry& entry) { return entry.vertex == vertex && entry.fragment == fragment && entry.format == format; });
            const auto build_state = [&] -> id<MTLRenderPipelineState> {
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
                std::erase_if(entries, [](const Pipeline_entry& entry) { return entry.vertex == nil || entry.fragment == nil; });
                return entries.emplace_back(Pipeline_entry{.vertex = vertex, .fragment = fragment, .state = [device newRenderPipelineStateWithDescriptor:description error:nullptr], .format = format})
                    .state;
            };
            const id<MTLRenderPipelineState> program = found != entries.end() ? found->state : build_state();
            const auto activate = [&] -> std::optional<id<MTLRenderCommandEncoder>> {
                [encoder setRenderPipelineState:program];
                [encoder setDepthStencilState:depth_state];
                [encoder setCullMode:MTLCullModeNone];
                return encoder;
            };
            return program != nil ? activate() : std::nullopt;
        };
        return vertex != nil && fragment != nil && depth_state != nil && fragment.device == device ? resolve() : std::nullopt;
    }
};

auto render_pass_of(Scene& state, CRhinoDisplayPipeline& pipeline) -> std::optional<Render_pass> {
    rhino_frame frame{};
    const bool ready = rhino_frame_read(&pipeline, ON_ZERO_TOLERANCE, &frame) == rhino_status_done && frame.render_encoder != nullptr && frame.device != nullptr;
    const auto make_pass = [&] -> std::optional<Render_pass> {
        const auto device = (__bridge id<MTLDevice>)frame.device;
        const auto encoder = (__bridge id<MTLRenderCommandEncoder>)frame.render_encoder;
        Shaders& shaders = state.shaders && state.shaders->device == device ? *state.shaders : *(state.shaders = std::make_shared<Shaders>(device));
        const id<MTLDepthStencilState> depth = pipeline.DepthMode() == DM_ALWAYS_IN_FRONT ? shaders.depth_always : shaders.depth_less_equal;
        return Render_pass{.device = device, .encoder = encoder, .shaders = shaders, .depth = depth, .frame = frame};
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
        const simd_float4 pointer =
            hand.transform([](const ON_3dPoint& point) { return simd_float4{static_cast<float>(point.x), static_cast<float>(point.y), static_cast<float>(point.z), 1.0F}; }).value_or(simd_float4{});
        const simd_float4 tint = rgba(with_opacity(look.fill, look.opacity));
        const auto scalars = slice(reader.rows().scalars, field.scalars)
                             | std::views::transform([&](const rhino_scalar& scalar) { return static_cast<float>(evaluate(reader, scalar)); })
                             | std::ranges::to<std::vector>();
        const auto ready =
            render_pass_of(state, pipeline)
                .and_then([&](const Render_pass& pass) { return pass.bound(pass.shaders.get().project, (__bridge id<MTLFunction>)field.program, MTLBlendFactorOneMinusSourceAlpha, pass.depth); })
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
        const Burst_uniforms uniforms{.center = center, .extent = extent, .seed = burst.seed, .progress = elapsed, .weight = static_cast<float>(look.dpi)};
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

auto draw_effect(Scene& state, const Reader& reader, const rhino_inset& inset, const Candidate& candidate, const Look& look, const View& view, CRhinoDisplayPipeline& pipeline) -> void {
    const id<MTLDevice> device = pipeline.GetMetalDevice();
    const bool active = device != nil && pipeline.GetMetalRenderCommandEncoder() != nil && !pipeline.IsCloned() && look.opacity > 0.0;
    const ON_2dPoint at = candidate.anchor.at;
    const double radius = 0.5 * candidate.anchor.box.Diagonal().x;
    const bool model = inset.texture == nullptr && inset.image == rhino_handle{};
    const auto picture = inset.image == rhino_handle{} ? std::nullopt
                                                       : state.viewport->drawings.find(inset.image)
                                                             .transform([](const auto& drawing) {
                                                                 return drawing.get().visit(values::Overloaded{
                                                                     [](const viewport::Bitmap& bitmap) static { return std::optional<const viewport::Bitmap&>{bitmap}; },
                                                                     [](const viewport::Path&) static { return std::optional<const viewport::Bitmap&>{}; }
                                                                 });
                                                             })
                                                             .value_or(std::nullopt);
    const auto captured = [&] -> Capture& {
        auto& held = reader.cache(candidate.primitive).capture;
        return held ? *held : *(held = std::shared_ptr<Capture>{new Capture{}, values::Release_on_main_thread<Capture>{}});
    };
    const ON_3dPoint center = pipeline.ModelTransform() * place_of(reader, inset.center);
    double pixels{};
    const bool measured = model && view.viewport && view.viewport->GetWorldToScreenScale(center, &pixels);
    const double scale = measured ? pixels * candidate.zoom : 0.0;
    const id<MTLTexture> image = !active                           ? nil
                                 : inset.texture != nullptr        ? (__bridge id<MTLTexture>)inset.texture
                                 : picture                         ? captured().pixels(device, *picture, inset.image)
                                 : ON_IsValidPositiveNumber(scale) ? captured().model(reader, inset, pipeline, center, scale, ON_Round(2.0 * radius))
                                                                   : nil;
    const auto show = [&](id<MTLTexture> surface) {
        const bool flipped = model || (picture && picture->bottom_up);
        const double zoom = model ? 1.0 : candidate.zoom;
        const double unit = model ? std::pow(10.0, std::floor(std::log10(radius / scale))) : 0.0;
        const double length = unit * (5.0 * unit * scale <= radius ? 5.0 : 2.0 * unit * scale <= radius ? 2.0 : 1.0);
        const double baseline = radius * 0.6;
        const double width = look.width * look.dpi;
        const double spread = look.halo_width * look.dpi;
        const ON_Color ink = visible(look.ink) ? look.ink : look.stroke;
        const ON_Color rim = visible(look.stroke) ? look.stroke : ink;
        const Inset_uniforms uniforms{
            .ink = rgba(ink),
            .rim = rgba(rim),
            .halo = rgba(look.halo),
            .wash = rgba(visible(look.fill) ? look.fill : look.halo) * static_cast<float>(std::min(look.dpi / radius, 1.0)),
            .center = model ? simd_float2{0.5F, 0.5F} : simd_float2{static_cast<float>(inset.sample.x), static_cast<float>(flipped ? 1.0 - inset.sample.y : inset.sample.y)},
            .texel = {static_cast<float>(1.0 / (static_cast<double>(surface.width) * zoom)), static_cast<float>((flipped ? -1.0 : 1.0) / (static_cast<double>(surface.height) * zoom))},
            .radius = static_cast<float>(radius),
            .width = static_cast<float>(width),
            .spread = static_cast<float>(spread),
            .opacity = static_cast<float>(look.opacity),
            .zoom = static_cast<float>(zoom),
            .ruler = static_cast<float>(0.5 * length * scale),
            .baseline = static_cast<float>(baseline),
            .weight = static_cast<float>(look.dpi)
        };
        const auto corner = [&](double across, double down) {
            const simd_float2 xy = screen_of(view, at + ON_2dVector{across, down});
            return Surface_vertex{.clip = {xy.x, xy.y, 0.0F, 1.0F}, .world = {}, .plane = {static_cast<float>(across), static_cast<float>(down)}};
        };
        const std::array corners{corner(-radius, -radius), corner(radius, -radius), corner(-radius, radius), corner(radius, radius)};
        const auto leader = candidate.origin.and_then([&](ON_2dPoint origin) { return origin.DistanceTo(at) > radius && width > 0.0 ? std::optional{origin} : std::nullopt; });
        std::ranges::for_each(leader, [&](ON_2dPoint origin) {
            const ON_2dVector delta = origin - at;
            const ON_2fPoint from{origin};
            const ON_2fPoint to{at + radius * delta.UnitVector()};
            const auto lead = [&](ON_Color color, double thickness) {
                pipeline.Draw2dLine(from.x, from.y, to.x, to.y, with_opacity(color, look.opacity), static_cast<float>(thickness), RhinoDashStyle::Solid, false);
            };
            std::ranges::for_each(painted(look.halo, spread > 0.0 ? 1.0 : 0.0), [&](ON_Color color) { lead(color, width + 2.0 * spread); });
            lead(rim, width);
        });
        const auto ready = render_pass_of(state, pipeline).and_then([](const Render_pass& pass) {
            const Shaders& shaders = pass.shaders.get();
            return pass.bound(shaders.project, shaders.magnified, MTLBlendFactorOneMinusSourceAlpha, shaders.depth_always);
        });
        std::ranges::for_each(ready, [&](id<MTLRenderCommandEncoder> encoder) {
            [encoder setVertexBytes:corners.data() length:sizeof(corners) atIndex:0U];
            [encoder setFragmentTexture:surface atIndex:0U];
            [encoder setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:0U];
            [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0U vertexCount:corners.size()];
        });
        const auto label_scale = [&](double distance) {
            const ON_wString text = format(reader.rows(),
                rhino_format{.factor = 1.0, .items = {}, .pieces = {}, .suffix = {}, .unset = {}, .digits = -1, .dimension = 1, .kind = rhino_format_kind_length, .angle = {}, .reserved = {}},
                distance,
                view.document);
            const auto& style = look.row.get();
            const Run run = measure(std::array{Word{.text = text, .font = style.font}}, reader.rows(), style, look.font_size, look.dpi);
            const ON_2dPoint origin = at + ON_2dVector{-0.5 * (run.max.x + run.min.x), baseline - (3.0 * look.dpi) - run.max.y};
            const Anchor anchor = anchor_of(run, origin, 0.0, style, look.dpi);
            const bool fits = anchor.box.MaximumDistanceTo(ON_3dPoint{at}) < radius - spread - width;
            const auto place = [&] {
                Look caption = look;
                caption.ink = ink;
                caption.fill = look.halo;
                caption.width = 0.0;
                label(pipeline, run, anchor, caption, false, std::nullopt);
            };
            fits ? place() : skip();
        };
        ready && model && look.font_size > 0.0 ? label_scale(length) : skip();
    };
    active&& image.device == device ? show(image) : skip();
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
        const auto station_at = [&](const ON_3dPoint& point, double distance, double length) {
            return Station{.clip = projected(projected_model, point), .point = point, .screen = ON_2dPoint{screen * point}, .distance = distance, .length = length};
        };
        auto stations = std::views::concat(std::views::single(lines.front().from), lines | std::views::transform([](const ON_Line& line) { return line.to; }))
                        | std::views::transform([&](const ON_3dPoint& point) { return station_at(point, 0.0, 0.0); })
                        | std::ranges::to<std::vector>();
        std::partial_sum(stations.begin(), stations.end(), stations.begin(), [](const Station& held, const Station& next) {
            return Station{
                .clip = next.clip,
                .point = next.point,
                .screen = next.screen,
                .distance = held.distance + held.screen.DistanceTo(next.screen),
                .length = held.length + held.point.DistanceTo(next.point)
            };
        });
        const double total_screen = stations.back().distance;
        const double total_world = stations.back().length;
        const auto emit = [&] -> bool {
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
            const bool radial = gradient && gradient->type == ON_GradientType::Radial;
            const double radial_span = radial ? gradient->from.DistanceTo(gradient->to) : 1.0;
            const auto dash = static_cast<float>(look.dash_on * look.dpi);
            const auto cycle = dash > 0.0F && look.dash_off > 0.0 ? dash + static_cast<float>(look.dash_off * look.dpi) : 0.0F;
            const auto gradient_coord = [&](const Station& station) -> packed_float3 {
                const auto radial_offset = [&] { return packed_point(ON_3dPoint{(station.point - gradient->from) / radial_span}); };
                const auto linear_offset = [&] {
                    const double along = total_world > 0.0 && std::isfinite(total_world) ? std::lerp(fraction.Min(), fraction.Max(), station.length / total_world) : fraction.Min();
                    return packed_point(ON_3dPoint{along, 0.0, 0.0});
                };
                return !gradient ? packed_point(ON_3dPoint::Origin) : radial ? radial_offset() : linear_offset();
            };
            std::vector<Stroke_vertex> vertices;
            vertices.reserve(6U * lines.size());
            const double peak = double{style.taper_position} * total_screen;
            std::ranges::for_each(stations | std::views::pairwise | std::views::filter([](const auto& segment) {
                const auto& [start, finish] = segment;
                return finish.distance > start.distance && start.clip.w > 0.0F && finish.clip.w > 0.0F;
            }),
                [&](const auto& segment) {
                    const auto& [start, finish] = segment;
                    const ON_2dVector along = (finish.screen - start.screen) / (finish.distance - start.distance);
                    const auto edge = [&](const Station& station) {
                        const auto width = static_cast<float>(breadth(station.distance / total_screen) * look.dpi);
                        const simd_float4 offset = width * station.clip.w * simd_float4{static_cast<float>(along.y / port_width), static_cast<float>(along.x / port_height), 0.0F, 0.0F};
                        const packed_float3 coord = gradient_coord(station);
                        const auto distance = static_cast<float>(station.distance);
                        return Edge_pair{
                            .left = Stroke_vertex{.clip = station.clip - offset, .coord = coord, .distance = distance},
                            .right = Stroke_vertex{.clip = station.clip + offset, .coord = coord, .distance = distance}
                        };
                    };
                    const Edge_pair first = edge(start);
                    const Edge_pair last = edge(finish);
                    const auto split = [&] {
                        const double blend = (peak - start.distance) / (finish.distance - start.distance);
                        const double weight = blend * double{start.clip.w};
                        const double denom = weight + ((1.0 - blend) * double{finish.clip.w});
                        const double line_at = denom == 0.0 ? blend : weight / denom;
                        const Edge_pair middle = edge(station_at(ON_Line{start.point, finish.point}.PointAt(line_at), peak, std::lerp(start.length, finish.length, line_at)));
                        return std::array{first.left, first.right, middle.left, first.right, middle.right, middle.left, middle.left, middle.right, last.left, middle.right, last.right, last.left};
                    };
                    const auto whole = [&] { return std::array{first.left, first.right, last.left, first.right, last.right, last.left}; };
                    taper&& start.distance < peak&& peak < finish.distance ? vertices.append_range(split()) : vertices.append_range(whole());
                });
            const Stroke_uniforms uniforms{
                .color = packed(rgba(color)),
                .dash_on = dash,
                .dash_cycle = cycle,
                .repeat = gradient ? static_cast<float>(gradient->repeat) : 1.0F,
                .stop_count = gradient ? gradient->stops.UnsignedCount() : 0U,
                .mode = radial ? gradient_mode_radial : gradient_mode_linear
            };
            const auto encode_stroke = [&](const Render_pass& pass) -> bool {
                const Shaders& shaders = pass.shaders.get();
                const MTLBlendFactor destination = additive ? MTLBlendFactorOne : MTLBlendFactorOneMinusSourceAlpha;
                const id<MTLFunction> fragment = gradient ? shaders.gradient : shaders.ink;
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
                    return gradient ? attach_gradient() : attach_solid();
                };
                return pass.bound(shaders.stroke, fragment, destination, pass.depth)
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
