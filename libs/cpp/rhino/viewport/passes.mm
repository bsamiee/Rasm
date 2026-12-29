#include "passes.hxx"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <dispatch/dispatch.h>
#include <os/log.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#include "data/outcomes/lookup.hxx"
#include "data/outcomes/requirements.hxx"
#include "displays.hxx"
#include "frames.h"
#include "graphics/scheduling/errors.hxx"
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
    const bool inlined = bytes.size() <= inline_bytes;
    const id<MTLBuffer> buffer = inlined ? nil : [encoder.device newBufferWithBytes:bytes.data() length:bytes.size() options:MTLResourceStorageModeShared];
    return require(!bytes.empty() && (inlined || buffer != nil), bytes.empty() ? values::Rhino_error::invalid : values::Rhino_error::out_of_memory).transform([&] {
        const id<MTLRenderCommandEncoder> vertex = (stages & MTLRenderStageVertex) != 0U ? encoder : nil;
        const id<MTLRenderCommandEncoder> fragment = (stages & MTLRenderStageFragment) != 0U ? encoder : nil;
        inlined ? [vertex setVertexBytes:bytes.data() length:bytes.size() atIndex:index] : [vertex setVertexBuffer:buffer offset:0U atIndex:index];
        inlined ? [fragment setFragmentBytes:bytes.data() length:bytes.size() atIndex:index] : [fragment setFragmentBuffer:buffer offset:0U atIndex:index];
    });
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

auto Pass_pipelines::compiled(const Pass::Format& format, const Stage& stage) const -> Compiled {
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
    return {
        .vertex = stage.vertex,
        .fragment = stage.fragment,
        .state = graphics::scheduling::required<id<MTLRenderPipelineState>>(state, error, graphics::scheduling::text(stage.fragment.name)).transform_error(refusal_of).value_or(nil),
        .destination = stage.destination,
        .topology = stage.topology,
        .format = format
    };
}

auto Pass_pipelines::cached(const Pass::Format& format, const Stage& stage) const -> std::optional<id<MTLRenderPipelineState>> {
    const auto matches = [&](const Compiled& row) {
        return row.format == format && row.destination == stage.destination && row.topology == stage.topology && row.vertex == stage.vertex && row.fragment == stage.fragment;
    };
    return data::outcomes::find(compiled_, matches).transform(&Compiled::state);
}

auto Pass_pipelines::prepare(const Pass::Format& format, std::span<const Stage> stages) -> void {
    const auto missing = [&](const Stage& stage) { return stage.vertex != nil && stage.fragment != nil && !cached(format, stage); };
    const auto wanted = gate_.run([&] { return stages | std::views::filter(missing) | std::ranges::to<std::vector>(); });
    std::vector<Compiled> rows(wanted.size());
    const auto build = [&](std::size_t index) { rows[index] = compiled(format, wanted[index]); };
    dispatch_apply(rows.size(), DISPATCH_APPLY_AUTO, ^(std::size_t index) {
        build(index);
    });
    gate_.run([&] {
        std::erase_if(compiled_, [](const Compiled& row) static { return row.vertex == nil || row.fragment == nil; });
        const auto fresh = [&](std::size_t index) { return rows[index].state != nil && !cached(format, wanted[index]); };
        std::ranges::for_each(std::views::indices(rows.size()) | std::views::filter(fresh), [&](std::size_t index) { compiled_.push_back(std::move(rows[index])); });
    });
}

auto Pass_pipelines::bind(const Pass& pass, const Stage& stage, Depth_test depth) -> std::expected<void, values::Rhino_error> {
    const bool reads_depth = depth.shown != Depth_test::Shown::always || depth.written;
    return require(pass.encoder.device == device_ && (!reads_depth || pass.format.depth != MTLPixelFormatInvalid), values::Rhino_error::unsupported)
        .and_then([&] { return require(stage.vertex != nil && stage.fragment != nil, values::Rhino_error::failed); })
        .and_then([&] {
            const auto find = [&] { return gate_.run([&] { return cached(pass.format, stage); }); };
            return data::outcomes::present(find().or_else([&] {
                prepare(pass.format, std::span{&stage, 1UZ});
                return find();
            }),
                values::Rhino_error::failed);
        })
        .transform([&](id<MTLRenderPipelineState> state) {
            [pass.encoder setRenderPipelineState:state];
            [pass.encoder setDepthStencilState:depths_[std::to_underlying(depth.shown)][static_cast<std::size_t>(depth.written)]];
            [pass.encoder setCullMode:MTLCullModeNone];
        });
}

// --- [PASSES]

auto draw_in_pass(CRhinoDisplayPipeline& pipeline, const std::function<std::expected<void, values::Rhino_error>(const Pass&)>& draw) -> std::expected<void, values::Rhino_error> {
    rhino_frame_pass pass{};
    return read_frame(pipeline, ON_ZERO_TOLERANCE, true, pass).and_then([&](const rhino_frame& frame) {
        return draw(Pass{
            .encoder = (__bridge id<MTLRenderCommandEncoder>)frame.render_encoder,
            .format =
                {.samples = frame.raster_sample_count,
                    .colors = {static_cast<MTLPixelFormat>(frame.color_pixel_formats[0]), static_cast<MTLPixelFormat>(frame.color_pixel_formats[1])},
                    .depth = static_cast<MTLPixelFormat>(frame.depth_pixel_format),
                    .stencil = static_cast<MTLPixelFormat>(frame.stencil_pixel_format)},
            .frame = frame,
            .metadata = pass
        });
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
    const dispatch_data_t data = dispatch_data_create(archive.data(), archive.size(), nullptr, ^{});
    NSError* error = nil;
    const id<MTLLibrary> library = data != nil ? [device newLibraryWithData:data error:&error] : nil;
    return graphics::scheduling::required<id<MTLLibrary>>(library, error, "the viewport has no Metal library").transform_error(refusal_of);
}

}
