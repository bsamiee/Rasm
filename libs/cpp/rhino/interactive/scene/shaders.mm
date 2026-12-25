#include "rhino/interactive/scene/shaders.hpp"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <dispatch/dispatch.h>
#include <magic_enum/magic_enum.hpp>
#include <os/log.h>
#include <simd/packed.h>
#include <simd/vector_types.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string_view>
#include <tuple>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/interactive/scene/effects.hpp"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/projections.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/errors.h"
#include "rhino/viewport/frames.h"

namespace rhino::interactive::scene {

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

template <typename Stage>
auto functions_of(id<MTLLibrary> library) {
    const auto load = [library](Stage stage) {
        const std::string_view name = magic_enum::enum_name(stage);
        NSString* const symbol = [[NSString alloc] initWithBytes:name.data() length:name.size() encoding:NSASCIIStringEncoding];
        return symbol != nil ? [library newFunctionWithName:symbol] : nil;
    };
    return std::apply([&load](auto... stages) { return std::array<id<MTLFunction>, sizeof...(stages)>{load(stages)...}; }, magic_enum::enum_values<Stage>());
}

auto depth_state_of(id<MTLDevice> device, Occlusion occlusion) -> id<MTLDepthStencilState> {
    const auto comparison = [occlusion] {
        switch (occlusion) {
        case Occlusion::hidden:
            return MTLCompareFunctionGreater;
        case Occlusion::tested:
            return MTLCompareFunctionLessEqual;
        case Occlusion::front:
            return MTLCompareFunctionAlways;
        }
        __builtin_verbose_trap("scene", "occlusion outside Occlusion");
    };
    MTLDepthStencilDescriptor* const description = [MTLDepthStencilDescriptor new];
    description.depthCompareFunction = comparison();
    return [device newDepthStencilStateWithDescriptor:description];
}

}

struct Shaders {
    enum class Vertex : std::uint8_t { surface_vertex, stroke_vertex, burst_vertex };

    struct Pipeline {
        __weak id<MTLFunction> fragment{};
        MTLBlendFactor destination{};
        id<MTLRenderPipelineState> state{};
        Render_pass::Format format{};
        Vertex vertex{};
    };

    id<MTLDevice> device;
    std::array<id<MTLFunction>, magic_enum::enum_count<Vertex>()> vertices;
    std::array<id<MTLFunction>, magic_enum::enum_count<Fragment>()> fragments;
    std::array<id<MTLDepthStencilState>, magic_enum::enum_count<Occlusion>()> depths;
    std::vector<Pipeline> pipelines{};
    Render_pass::Stroke_buffers stroke{};

    explicit Shaders(id<MTLDevice> target, id<MTLLibrary> library)
        : device{target},
          vertices{functions_of<Vertex>(library)},
          fragments{functions_of<Fragment>(library)},
          depths{std::apply(
              [target](auto... occlusions) { return std::array<id<MTLDepthStencilState>, sizeof...(occlusions)>{depth_state_of(target, occlusions)...}; }, magic_enum::enum_values<Occlusion>())} {}

    auto compiled(Vertex vertex, id<MTLFunction> fragment, const Render_pass::Format& format, MTLBlendFactor destination) const -> Pipeline;

    auto ready(const Render_pass::Format& format) -> void;

    auto program(Vertex vertex, id<MTLFunction> fragment, const Render_pass::Format& format, MTLBlendFactor destination) -> id<MTLRenderPipelineState>;
};

namespace {

auto vertex_of(Fragment stage) -> Shaders::Vertex {
    switch (stage) {
    case Fragment::stroke_fragment:
        return Shaders::Vertex::stroke_vertex;
    case Fragment::burst_fragment:
        return Shaders::Vertex::burst_vertex;
    case Fragment::inset_fragment:
        return Shaders::Vertex::surface_vertex;
    }
    __builtin_verbose_trap("scene", "fragment outside Fragment");
}

}

auto Shaders::compiled(Vertex vertex, id<MTLFunction> fragment, const Render_pass::Format& format, MTLBlendFactor destination) const -> Pipeline {
    MTLRenderPipelineDescriptor* const description = [MTLRenderPipelineDescriptor new];
    description.vertexFunction = vertices[std::to_underlying(vertex)];
    description.fragmentFunction = fragment;
    description.rasterSampleCount = format.samples;
    description.inputPrimitiveTopology = vertex == Vertex::burst_vertex ? MTLPrimitiveTopologyClassPoint : MTLPrimitiveTopologyClassTriangle;
    description.depthAttachmentPixelFormat = format.depth;
    description.stencilAttachmentPixelFormat = format.stencil;
    description.colorAttachments[1].pixelFormat = format.colors[1];
    description.colorAttachments[1].writeMask = MTLColorWriteMaskNone;
    MTLRenderPipelineColorAttachmentDescriptor* const color = description.colorAttachments[0];
    color.pixelFormat = format.colors[0];
    color.blendingEnabled = YES;
    color.sourceRGBBlendFactor = MTLBlendFactorOne;
    color.sourceAlphaBlendFactor = MTLBlendFactorOne;
    color.destinationRGBBlendFactor = destination;
    color.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    NSError* error = nil;
    const id<MTLRenderPipelineState> state = [device newRenderPipelineStateWithDescriptor:description error:&error];
    const auto outcome = state != nil ? std::expected<id<MTLRenderPipelineState>, NSError*>{state} : std::unexpected{error};
    const auto report = [&](NSError* cause) {
        os_log_error(OS_LOG_DEFAULT, "viewport Metal pipeline %{public}@: %{public}@", fragment.name, cause);
        return cause;
    };
    return {.fragment = fragment, .destination = destination, .state = outcome.transform_error(report).value_or(nil), .format = format, .vertex = vertex};
}

auto Shaders::ready(const Render_pass::Format& format) -> void {
    static constexpr auto stages = magic_enum::enum_values<Fragment>();
    const auto absent = [&](const Render_pass::Format& wanted) { return !std::ranges::contains(pipelines, wanted, &Pipeline::format); };
    const auto compile = [&](const Render_pass::Format& wanted) {
        std::array<Pipeline, stages.size()> known{};
        const std::span<Pipeline> rows{known};
        const Shaders& held = *this;
        dispatch_apply(stages.size(), DISPATCH_APPLY_AUTO, ^(std::size_t index) {
            const id<MTLFunction> fragment = held.fragments[index];
            const Vertex vertex = vertex_of(stages[index]);
            rows[index] = fragment != nil && held.vertices[std::to_underlying(vertex)] != nil ? held.compiled(vertex, fragment, wanted, MTLBlendFactorOneMinusSourceAlpha) : Pipeline{};
        });
        pipelines.append_range(known | std::views::filter([](const Pipeline& row) static { return row.fragment != nil; }));
    };
    std::ranges::for_each(std::views::single(format) | std::views::filter(absent), compile);
}

auto Shaders::program(Vertex vertex, id<MTLFunction> fragment, const Render_pass::Format& format, MTLBlendFactor destination) -> id<MTLRenderPipelineState> {
    ready(format);
    std::erase_if(pipelines, [](const Pipeline& held) static { return held.fragment == nil; });
    const auto found =
        std::ranges::find_if(pipelines, [&](const Pipeline& held) { return held.vertex == vertex && held.destination == destination && held.format == format && held.fragment == fragment; });
    return found != pipelines.end() ? found->state : pipelines.emplace_back(compiled(vertex, fragment, format, destination)).state;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PASSES]

Render_pass::Render_pass(std::shared_ptr<Shaders> owner, const rhino_frame& active, const rhino_frame_pass& pass)
    : shaders{std::move(owner)},
      encoder{(__bridge id<MTLRenderCommandEncoder>)active.render_encoder},
      format{
          .samples = active.raster_sample_count,
          .colors = {static_cast<MTLPixelFormat>(active.color_pixel_formats[0]), static_cast<MTLPixelFormat>(active.color_pixel_formats[1])},
          .depth = static_cast<MTLPixelFormat>(active.depth_pixel_format),
          .stencil = static_cast<MTLPixelFormat>(active.stencil_pixel_format)
      },
      frame{active},
      metadata{pass} {}

auto Render_pass::stroke() const -> Stroke_buffers& { return shaders->stroke; }

auto Render_pass::projection() const -> std::optional<ON_Xform> { return valid(std::bit_cast<ON_Xform>(metadata.get().world_to_clip)); }

auto Render_pass::bound(std::variant<Fragment, id<MTLFunction>> source, Occlusion occlusion, MTLBlendFactor destination) const -> std::optional<id<MTLRenderCommandEncoder>> {
    Shaders& held = *shaders;
    const auto [vertex, fragment] = source.visit(values::Overloaded{
        [&held](Fragment stage) { return std::pair{vertex_of(stage), held.fragments[std::to_underlying(stage)]}; },
        [](id<MTLFunction> function) static { return std::pair{Shaders::Vertex::surface_vertex, function}; }
    });
    const id<MTLDepthStencilState> depth = held.depths[std::to_underlying(occlusion)];
    const bool usable = depth != nil && (occlusion == Occlusion::front || format.depth != MTLPixelFormatInvalid) && held.vertices[std::to_underlying(vertex)] != nil && fragment.device == held.device
                        && fragment.functionType == MTLFunctionTypeFragment;
    const id<MTLRenderPipelineState> program = usable ? held.program(vertex, fragment, format, destination) : nil;
    const auto activate = [&] -> std::optional<id<MTLRenderCommandEncoder>> {
        [encoder setRenderPipelineState:program];
        [encoder setDepthStencilState:depth];
        [encoder setCullMode:MTLCullModeNone];
        return encoder;
    };
    return program != nil ? activate() : std::nullopt;
}

namespace {

auto library_of(id<MTLDevice> device) -> id<MTLLibrary> {
    static constexpr auto archive = std::to_array<std::uint8_t>({
#embed "rasm-rhino-interactive.metallib"
    });
    const dispatch_data_t data = dispatch_data_create(archive.data(), archive.size(), nullptr, ^{});
    NSError* error = nil;
    const id<MTLLibrary> library = data != nil ? [device newLibraryWithData:data error:&error] : nil;
    const auto outcome = library != nil ? std::expected<id<MTLLibrary>, NSError*>{library} : std::unexpected{error};
    const auto report = [](NSError* cause) static {
        os_log_error(OS_LOG_DEFAULT, "viewport Metal library: %{public}@", cause);
        return cause;
    };
    return outcome.transform_error(report).value_or(nil);
}

}

auto draw_in_pass(Scene& state, CRhinoDisplayPipeline& pipeline, const std::function<bool(const Render_pass&)>& draw) -> bool {
    struct Drawing {
        std::reference_wrapper<Scene> state;
        std::reference_wrapper<const std::function<bool(const Render_pass&)>> draw;
    };

    Drawing drawing{.state = state, .draw = draw};
    const auto encode = [](void* context, const rhino_frame* frame, const rhino_frame_pass* pass) static -> rhino_status {
        const auto& target = *static_cast<const Drawing*>(context);
        return values::contain(rhino_status_failed, [&] {
            auto& shaders = target.state.get().shaders;
            const __unsafe_unretained auto encoder = (__bridge id<MTLRenderCommandEncoder>)frame->render_encoder;
            const auto device = encoder.device;
            const auto submit = [&] {
                const Render_pass borrowed{shaders && shaders->device == device ? shaders : (shaders = std::make_shared<Shaders>(device, library_of(device))), *frame, *pass};
                return target.draw.get()(borrowed) ? rhino_status_done : rhino_status_declined;
            };
            return device != nil && device == (__bridge id<MTLDevice>)frame->device && pass->attachments != rhino_frame_attachment_source_unavailable ? submit() : rhino_status_unsupported;
        });
    };
    return rhino_frame_draw(&pipeline, ON_ZERO_TOLERANCE, {.on = encode, .context = &drawing}) == rhino_status_done;
}

// --- [ENCODING]

namespace {

auto spilled(id<MTLRenderCommandEncoder> encoder, std::span<const std::byte> bytes) -> std::optional<id<MTLBuffer>> {
    const bool inlined = bytes.size() <= inline_buffer_limit;
    const id<MTLBuffer> buffer = inlined ? nil : [encoder.device newBufferWithBytes:bytes.data() length:bytes.size() options:MTLResourceStorageModeShared];
    return inlined || buffer != nil ? std::optional{buffer} : std::nullopt;
}

}

auto bind_rows(id<MTLRenderCommandEncoder> encoder, std::span<const std::byte> bytes, NSUInteger index) -> std::optional<id<MTLRenderCommandEncoder>> {
    return spilled(encoder, bytes).transform([&](id<MTLBuffer> buffer) {
        buffer == nil && !bytes.empty() ? [encoder setFragmentBytes:bytes.data() length:bytes.size() atIndex:index] : [encoder setFragmentBuffer:buffer offset:0U atIndex:index];
        return encoder;
    });
}

auto draw_surface(id<MTLRenderCommandEncoder> encoder, const std::array<Surface_vertex, 4>& corners) -> void {
    [encoder setVertexBytes:corners.data() length:sizeof(corners) atIndex:0U];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0U vertexCount:corners.size()];
}

auto draw_surface(id<MTLRenderCommandEncoder> encoder, std::span<const Surface_vertex> triangles) -> bool {
    const auto bytes = std::as_bytes(triangles);
    const auto draw = [&](id<MTLBuffer> buffer) {
        buffer == nil ? [encoder setVertexBytes:bytes.data() length:bytes.size() atIndex:0U] : [encoder setVertexBuffer:buffer offset:0U atIndex:0U];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0U vertexCount:triangles.size()];
        return true;
    };
    return triangles.empty() || spilled(encoder, bytes).transform(draw).value_or(false);
}

// --- [SHADER_VALUES]

auto packed(const ON_3dPoint& point) -> packed_float3 { return {.x = static_cast<float>(point.x), .y = static_cast<float>(point.y), .z = static_cast<float>(point.z)}; }

auto rgba(const ON_Color& color) -> simd_float4 {
    const CColorVec channels{color};
    return simd_float4{channels.x, channels.y, channels.z, 1.0F} * channels.w;
}

auto clipped(const ON_4dPoint& transformed) -> simd_float4 {
    return {static_cast<float>(transformed.x), static_cast<float>(transformed.y), static_cast<float>(0.5 * (transformed.w - transformed.z)), static_cast<float>(transformed.w)};
}

auto clipped(const View& view, const ON_2dPoint& at) -> simd_float2 {
    const ON_4iRect& port = view.port;
    return {
        static_cast<float>(2.0 * (at.x - port.left) / (static_cast<double>(port.right) - port.left) - 1.0),
        static_cast<float>(2.0 * (at.y - port.bottom) / (static_cast<double>(port.top) - port.bottom) - 1.0)
    };
}

}
