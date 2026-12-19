#include "rhino/interactive/scene/shaders.hpp"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <dispatch/data.h>
#include <magic_enum/magic_enum.hpp>
#include <simd/packed.h>
#include <simd/vector_types.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <optional>
#include <span>
#include <string_view>
#include <tuple>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/interactive/scene/effects.hpp"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/errors.h"
#include "rhino/viewport/frames.h"

namespace rhino::interactive::scene {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto library_of(id<MTLDevice> device) -> id<MTLLibrary> {
    static constexpr auto archive = std::to_array<std::uint8_t>({
#embed EFFECTS_METALLIB
    });
    const dispatch_data_t data = dispatch_data_create(archive.data(), archive.size(), nullptr, ^{});
    return data != nil ? [device newLibraryWithData:data error:nullptr] : nil;
}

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

// --- [SERVICES] ------------------------------------------------------------------------

struct Shaders {
    enum class Vertex : std::uint8_t { project, stroke, scatter };

    struct Pipeline {
        Vertex vertex{};
        __weak id<MTLFunction> fragment{};
        Render_pass::Format format{};
        MTLBlendFactor destination{};
        id<MTLRenderPipelineState> state{};
    };

    id<MTLDevice> device;
    std::array<id<MTLFunction>, magic_enum::enum_count<Vertex>()> vertices;
    std::array<id<MTLFunction>, magic_enum::enum_count<Fragment>()> fragments;
    std::array<id<MTLDepthStencilState>, magic_enum::enum_count<Occlusion>()> depths;
    std::vector<Pipeline> pipelines{};
    Render_pass::Stroke_buffers stroke{};

    explicit Shaders(id<MTLLibrary> library)
        : device{library.device},
          vertices{functions_of<Vertex>(library)},
          fragments{functions_of<Fragment>(library)},
          depths{std::apply([target = library.device](auto... occlusions) { return std::array<id<MTLDepthStencilState>, sizeof...(occlusions)>{depth_state_of(target, occlusions)...}; },
              magic_enum::enum_values<Occlusion>())} {}

    auto program(Vertex vertex, id<MTLFunction> fragment, const Render_pass::Format& format, MTLBlendFactor destination) -> id<MTLRenderPipelineState>;
};

auto Shaders::program(Vertex vertex, id<MTLFunction> fragment, const Render_pass::Format& format, MTLBlendFactor destination) -> id<MTLRenderPipelineState> {
    const auto found =
        std::ranges::find_if(pipelines, [&](const Pipeline& held) { return held.vertex == vertex && held.destination == destination && held.format == format && held.fragment == fragment; });
    const auto build = [&] -> id<MTLRenderPipelineState> {
        MTLRenderPipelineDescriptor* const description = [MTLRenderPipelineDescriptor new];
        description.vertexFunction = vertices[std::to_underlying(vertex)];
        description.fragmentFunction = fragment;
        description.rasterSampleCount = format.samples;
        description.depthAttachmentPixelFormat = format.depth;
        description.stencilAttachmentPixelFormat = format.stencil;
        description.colorAttachments[1].pixelFormat = format.colors[1];
        description.colorAttachments[1].writeMask = MTLColorWriteMaskNone;
        MTLRenderPipelineColorAttachmentDescriptor* const color = description.colorAttachments[0];
        color.pixelFormat = format.colors[0];
        color.blendingEnabled = YES;
        color.destinationRGBBlendFactor = destination;
        color.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        const id<MTLRenderPipelineState> state = [device newRenderPipelineStateWithDescriptor:description error:nullptr];
        std::erase_if(pipelines, [](const Pipeline& held) static { return held.fragment == nil; });
        return state != nil ? pipelines.emplace_back(Pipeline{.vertex = vertex, .fragment = fragment, .format = format, .destination = destination, .state = state}).state : nil;
    };
    return found != pipelines.end() ? found->state : build();
}

auto Render_pass::stroke() const -> Stroke_buffers& { return shaders->stroke; }

auto Render_pass::bound(std::variant<Fragment, id<MTLFunction>> source, Occlusion occlusion, MTLBlendFactor destination) const -> std::optional<id<MTLRenderCommandEncoder>> {
    Shaders& held = *shaders;
    const auto [vertex, fragment] = source.visit(values::Overloaded{
        [&held](Fragment stage) {
            const auto input = stage == Fragment::dust ? Shaders::Vertex::scatter : stage == Fragment::magnified ? Shaders::Vertex::project : Shaders::Vertex::stroke;
            return std::pair{input, held.fragments[std::to_underlying(stage)]};
        },
        [](id<MTLFunction> function) static { return std::pair{Shaders::Vertex::project, function}; }
    });
    const id<MTLDepthStencilState> depth = held.depths[std::to_underlying(occlusion)];
    const bool usable = depth != nil && held.vertices[std::to_underlying(vertex)] != nil && fragment.device == held.device;
    const id<MTLRenderPipelineState> program = usable ? held.program(vertex, fragment, format, destination) : nil;
    const auto activate = [&] -> std::optional<id<MTLRenderCommandEncoder>> {
        [encoder setRenderPipelineState:program];
        [encoder setDepthStencilState:depth];
        [encoder setCullMode:MTLCullModeNone];
        return encoder;
    };
    return program != nil ? activate() : std::nullopt;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto render_pass_of(Scene& state, CRhinoDisplayPipeline& pipeline) -> std::optional<Render_pass> {
    rhino_frame frame{};
    const bool ready = rhino_frame_read(&pipeline, ON_ZERO_TOLERANCE, &frame) == rhino_status_done && frame.render_encoder != nullptr;
    const auto begin = [&] {
        const auto encoder = (__bridge id<MTLRenderCommandEncoder>)frame.render_encoder;
        const id<MTLDevice> device = encoder.device;
        return Render_pass{
            .shaders = state.shaders && state.shaders->device == device ? state.shaders : (state.shaders = std::make_shared<Shaders>(library_of(device))),
            .encoder = encoder,
            .format = {
                .samples = frame.raster_sample_count,
                .colors = {static_cast<MTLPixelFormat>(frame.color_pixel_formats[0]), static_cast<MTLPixelFormat>(frame.color_pixel_formats[1])},
                .depth = static_cast<MTLPixelFormat>(frame.depth_pixel_format),
                .stencil = static_cast<MTLPixelFormat>(frame.stencil_pixel_format)
            }
        };
    };
    return ready ? std::optional{begin()} : std::nullopt;
}

auto bind_rows(id<MTLRenderCommandEncoder> encoder, std::span<const std::byte> bytes) -> std::optional<id<MTLRenderCommandEncoder>> {
    const bool inlined = bytes.size() <= inline_buffer_limit;
    const id<MTLBuffer> buffer = inlined ? nil : [encoder.device newBufferWithBytes:bytes.data() length:bytes.size() options:MTLResourceStorageModeShared];
    const auto bind = [&] {
        inlined && !bytes.empty() ? [encoder setFragmentBytes:bytes.data() length:bytes.size() atIndex:1U] : [encoder setFragmentBuffer:buffer offset:0U atIndex:1U];
        return encoder;
    };
    return inlined || buffer != nil ? std::optional{bind()} : std::nullopt;
}

auto draw_surface(id<MTLRenderCommandEncoder> encoder, const std::array<Surface_vertex, 4>& corners) -> void {
    [encoder setVertexBytes:corners.data() length:sizeof(corners) atIndex:0U];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0U vertexCount:corners.size()];
}

// --- [SHADER_VALUES]

auto packed(const ON_3dPoint& point) -> packed_float3 { return {.x = static_cast<float>(point.x), .y = static_cast<float>(point.y), .z = static_cast<float>(point.z)}; }

auto rgba(const ON_Color& color) -> simd_float4 {
    const CColorVec channels{color};
    return simd_float4{channels.x, channels.y, channels.z, 1.0F} * channels.w;
}

auto clip_xform_of(const View& view) -> std::optional<ON_Xform> {
    ON_Xform clip;
    return view.viewport && view.viewport->GetXform(ON::world_cs, ON::clip_cs, clip) ? std::optional{clip} : std::nullopt;
}

auto clipped(const ON_4dPoint& transformed) -> simd_float4 {
    return {static_cast<float>(transformed.x), static_cast<float>(transformed.y), static_cast<float>(0.5 * (transformed.w - transformed.z)), static_cast<float>(transformed.w)};
}

auto clipped(const View& view, const ON_2dPoint& at) -> simd_float2 {
    const ON_4iRect& port = view.port;
    return {
        static_cast<float>((2.0 * (at.x - std::min(port.left, port.right)) / std::abs(port.Width())) - 1.0),
        static_cast<float>(1.0 - (2.0 * (at.y - std::min(port.top, port.bottom)) / std::abs(port.Height())))
    };
}

}
