#include "passes.hxx"

#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <optional>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <dispatch/dispatch.h>
#include <os/log.h>

#include "data/outcomes/lookup.hxx"
#include "data/outcomes/requirements.hxx"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/queue.hxx"
#include "graphics/scheduling/transients.hxx"
#include "rhino/boundary.hxx"
#include "rhino/errors.hxx"

using data::outcomes::require;

namespace rhino::viewport {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto archive = std::to_array<std::uint8_t>({
#embed "rasm-rhino-objects.metallib"
});

// --- [OPERATIONS] ----------------------------------------------------------------------

auto depth_state(id<MTLDevice> device, MTLCompareFunction comparison, bool written) -> id<MTLDepthStencilState> {
    MTLDepthStencilDescriptor* const description = [MTLDepthStencilDescriptor new];
    description.depthCompareFunction = comparison;
    description.depthWriteEnabled = written;
    return [device newDepthStencilStateWithDescriptor:description];
}

}

auto Pass::projection() const -> std::optional<ON_Xform> {
    const auto world_to_clip = std::bit_cast<ON_Xform>(metadata.get().world_to_clip);
    return world_to_clip.IsValid() ? std::optional{world_to_clip} : std::nullopt;
}

auto Pass::bind(std::span<const std::byte> bytes, MTLRenderStages stages, NSUInteger index) const -> std::expected<void, values::Rhino_error> {
    const id<MTLRenderCommandEncoder> vertex = (stages & MTLRenderStageVertex) != 0U ? encoder : nil;
    const id<MTLRenderCommandEncoder> fragment = (stages & MTLRenderStageFragment) != 0U ? encoder : nil;
    const auto inlined = [&] {
        [vertex setVertexBytes:bytes.data() length:bytes.size() atIndex:index];
        [fragment setFragmentBytes:bytes.data() length:bytes.size() atIndex:index];
    };
    const auto bind_buffer = [&](id<MTLBuffer> buffer) {
        [vertex setVertexBuffer:buffer offset:0U atIndex:index];
        [fragment setFragmentBuffer:buffer offset:0U atIndex:index];
    };
    return bytes.size() <= inline_bytes ? require(!bytes.empty(), values::Rhino_error::invalid).transform(inlined)
                                        : graphics::scheduling::buffer({.device = encoder.device}, bytes).transform_error(refusal_of).transform(bind_buffer);
}

auto metal_clip(const ON_4dPoint& point) -> simd_float4 {
    return {static_cast<float>(point.x), static_cast<float>(point.y), static_cast<float>(0.5 * (point.w - point.z)), static_cast<float>(point.w)};
}

auto metal_clip(const ON_Xform& projection) -> packed_float4x4 {
    const auto column = [&projection](const ON_4dPoint& axis) { return std::bit_cast<packed_float4>(metal_clip(projection * axis)); };
    return {.rows = {column(ON_4dPoint{1.0, 0.0, 0.0, 0.0}), column(ON_4dPoint{0.0, 1.0, 0.0, 0.0}), column(ON_4dPoint{0.0, 0.0, 1.0, 0.0}), column(ON_4dPoint{0.0, 0.0, 0.0, 1.0})}};
}

// --- [PIPELINES]

Pass_pipelines::Pass_pipelines(id<MTLDevice> device)
    : device_{device},
      depths_{std::apply([device](auto... compare) { return std::array{std::array{depth_state(device, compare, false), depth_state(device, compare, true)}...}; },
          std::array{MTLCompareFunctionGreater, MTLCompareFunctionLessEqual, MTLCompareFunctionAlways})} {}

auto Pass_pipelines::pipeline(const Pass::Format& format, const Stage& stage) -> std::expected<id<MTLRenderPipelineState>, values::Rhino_error> {
    const auto cached = [&] -> std::optional<id<MTLRenderPipelineState>> {
        return data::outcomes::find(compiled_, [&](const Compiled& row) {
            return row.format == format && row.destination == stage.destination && row.topology == stage.topology && row.vertex == stage.vertex && row.fragment == stage.fragment;
        }).transform([](const Compiled& row) static { return row.state; });
    };
    const auto compile = [&] {
        MTLRenderPipelineDescriptor* const description = [MTLRenderPipelineDescriptor new];
        description.vertexFunction = stage.vertex;
        description.fragmentFunction = stage.fragment;
        description.rasterSampleCount = format.samples;
        description.inputPrimitiveTopology = stage.topology;
        description.depthAttachmentPixelFormat = format.depth;
        description.stencilAttachmentPixelFormat = format.stencil;
        description.colorAttachments[1].pixelFormat = format.colors[1];
        description.colorAttachments[1].writeMask = MTLColorWriteMaskNone;
        MTLRenderPipelineColorAttachmentDescriptor* const color = description.colorAttachments[0];
        color.pixelFormat = format.colors[0];
        color.blendingEnabled = YES;
        color.sourceRGBBlendFactor = MTLBlendFactorOne;
        color.sourceAlphaBlendFactor = MTLBlendFactorOne;
        color.destinationRGBBlendFactor = stage.destination;
        color.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        NSError* error = nil;
        const id<MTLRenderPipelineState> state = [device_ newRenderPipelineStateWithDescriptor:description error:&error];
        return graphics::scheduling::required<id<MTLRenderPipelineState>>(state, error, graphics::scheduling::text(stage.fragment.name))
            .transform_error(refusal_of)
            .transform([&](id<MTLRenderPipelineState> built) {
                return gate_.run([&] {
                    std::erase_if(compiled_, [](const Compiled& row) static { return row.vertex == nil || row.fragment == nil; });
                    const auto existing = cached();
                    return existing ? *existing : compiled_.emplace_back(stage.vertex, stage.fragment, built, stage.destination, stage.topology, format).state;
                });
            });
    };
    return require(stage.vertex != nil && stage.fragment != nil, values::Rhino_error::failed).and_then([&] { return data::outcomes::present(gate_.run(cached), compile); });
}

auto Pass_pipelines::prepare(const Pass::Format& format, std::span<const Stage> stages) -> void {
    const auto build = [&](std::size_t index) { return pipeline(format, stages[index]); };
    dispatch_apply(stages.size(), DISPATCH_APPLY_AUTO, ^(std::size_t index) {
        values::contain([&] { return build(index); });
    });
}

auto Pass_pipelines::bind(const Pass& pass, const Stage& stage, Depth_test depth) -> std::expected<void, values::Rhino_error> {
    const bool reads_depth = depth.shown != Depth_test::Shown::always || depth.written;
    const id<MTLDepthStencilState> test = depths_[std::to_underlying(depth.shown)][static_cast<std::size_t>(depth.written)];
    return require(pass.encoder.device == device_ && (!reads_depth || pass.format.depth != MTLPixelFormatInvalid), values::Rhino_error::unsupported)
        .and_then([&] { return require(test != nil, values::Rhino_error::out_of_memory); })
        .and_then([&] { return pipeline(pass.format, stage); })
        .transform([&](id<MTLRenderPipelineState> state) {
            [pass.encoder setRenderPipelineState:state];
            [pass.encoder setDepthStencilState:test];
            [pass.encoder setCullMode:MTLCullModeNone];
        });
}

// --- [RESOURCES]

auto refusal_of(const graphics::scheduling::Failure& failure) -> values::Rhino_error {
    os_log_error(OS_LOG_DEFAULT, "viewport: %{public}s", failure.message.c_str());
    switch (failure.cause) {
    case graphics::scheduling::Cause::invalid:
        return values::Rhino_error::invalid;
    case graphics::scheduling::Cause::missing:
        return values::Rhino_error::missing;
    case graphics::scheduling::Cause::unsupported:
        return values::Rhino_error::unsupported;
    case graphics::scheduling::Cause::out_of_memory:
        return values::Rhino_error::out_of_memory;
    case graphics::scheduling::Cause::cancelled:
        return values::Rhino_error::declined;
    case graphics::scheduling::Cause::failed:
    case graphics::scheduling::Cause::timed_out:
    case graphics::scheduling::Cause::diverged:
    case graphics::scheduling::Cause::interrupted:
        return values::Rhino_error::failed;
    }
    __builtin_verbose_trap("viewport", "cause outside Cause");
}

auto library_of(id<MTLDevice> device) -> std::expected<id<MTLLibrary>, values::Rhino_error> {
    return graphics::scheduling::library_of(device, {.path = nullptr, .bytes = archive.data(), .size = archive.size()}).transform_error(refusal_of);
}

auto function_of(id<MTLLibrary> library, NSString* name, MTLFunctionConstantValues* constants) -> std::expected<id<MTLFunction>, values::Rhino_error> {
    NSError* error = nil;
    const id<MTLFunction> made = [library newFunctionWithName:name constantValues:constants error:&error];
    return graphics::scheduling::required<id<MTLFunction>>(made, error, graphics::scheduling::text(name)).transform_error(refusal_of);
}

}
