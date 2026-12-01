#include "rhino/display/frames.hpp"

#import <Metal/MTLCommandQueue.h>
#import <Metal/MTLDevice.h>
#import <Metal/MTLPixelFormat.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/display/display.h"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::display {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

using Query = auto (CRhinoDisplayPipeline::*)() const -> bool;

// --- [MODELS] --------------------------------------------------------------------------

struct Channel {
    UINT channel;
    bool technical_color;
    bool post_processed_resolve;
};

// --- [TABLES] --------------------------------------------------------------------------

constexpr auto queries = std::to_array<Row<RasmRhinoFrameFlagBits, Query>>({
    {.face = RasmRhinoFrameFlagBitsObjectsShouldDrawWires, .sdk = &CRhinoDisplayPipeline::ObjectsShouldDrawWires},
    {.face = RasmRhinoFrameFlagBitsObjectsShouldDrawShadedMeshes, .sdk = &CRhinoDisplayPipeline::ObjectsShouldDrawShadedMeshes},
    {.face = RasmRhinoFrameFlagBitsObjectsShouldDrawSilhouetteHighlights, .sdk = &CRhinoDisplayPipeline::ObjectsShouldDrawSilhouetteHightlights},
    {.face = RasmRhinoFrameFlagBitsInHiddenLinePass, .sdk = &CRhinoDisplayPipeline::InHiddenLinePass},
    {.face = RasmRhinoFrameFlagBitsSilhouetteAttrIsOn, .sdk = &CRhinoDisplayPipeline::SilhouetteAttrIsOn},
    {.face = RasmRhinoFrameFlagBitsTechPreProcessingObjects, .sdk = &CRhinoDisplayPipeline::TechPreProcessingObjects},
    {.face = RasmRhinoFrameFlagBitsTechPreProcessingVisibleMeshes, .sdk = &CRhinoDisplayPipeline::TechPreProcessingVisibleMeshes},
    {.face = RasmRhinoFrameFlagBitsTechDrawingHiddenLines, .sdk = &CRhinoDisplayPipeline::TechDrawingHiddenLines},
    {.face = RasmRhinoFrameFlagBitsTechDrawingNonTechObjects, .sdk = &CRhinoDisplayPipeline::TechDrawingNonTechObjects},
});

constexpr auto channels = std::to_array<Channel>({
    {.channel = CSupportChannels::SC_PREDRAWOBJECTS, .technical_color = true, .post_processed_resolve = false},
    {.channel = CSupportChannels::SC_POSTDRAWOBJECTS, .technical_color = false, .post_processed_resolve = false},
    {.channel = CSupportChannels::SC_DRAWFOREGROUND, .technical_color = false, .post_processed_resolve = false},
    {.channel = CSupportChannels::SC_DRAWOVERLAY, .technical_color = false, .post_processed_resolve = true},
});

constexpr Correspondence color_formats{
    Row{.face = CRhinoDisplayEngine::EDynamicRange::DR_STANDARD, .sdk = MTLPixelFormatRGBA8Unorm},
    Row{.face = CRhinoDisplayEngine::EDynamicRange::DR_MEDIUM, .sdk = MTLPixelFormatRGBA16Float},
    Row{.face = CRhinoDisplayEngine::EDynamicRange::DR_HIGH, .sdk = MTLPixelFormatRGBA32Float},
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto thickness_of(const CRhinoDisplayPipeline& pipeline) -> std::optional<double> {
    double scale = 0.0;
    const CRhinoViewport* const viewport = pipeline.GetRhinoVP();
    return viewport != nullptr && viewport->IsThickDisplayActive(&scale) ? std::optional{scale} : std::nullopt;
}

auto sample_count_of(id<MTLDevice> device) -> NSUInteger {
    const std::array<NSUInteger, 3> counts{static_cast<NSUInteger>(RhinoApp().AppSettings().DisplaySettings().m_MsaaSampleCount), 4U, 2U};
    const auto supported = std::ranges::find_if(counts, [device](NSUInteger count) { return static_cast<bool>([device supportsTextureSampleCount:count]); });
    return supported == counts.end() ? NSUInteger{1} : *supported;
}

auto pass_of(CRhinoDisplayPipeline& pipeline, id<MTLCommandQueue> queue, const RasmRhinoFrame& frame) -> RasmRhinoFrame {
    const id<MTLRenderCommandEncoder> encoder = pipeline.GetMetalRenderCommandEncoder();
    const CRhinoDisplayEngine* const engine = pipeline.Engine();
    const CDisplayPipelineAttributes* const attributes = pipeline.DisplayAttrs();
    const CChannelAttributes* const active = pipeline.ChannelAttrs();
    const auto channel = active == nullptr ? channels.end() : std::ranges::find(channels, active->m_nActiveChannel, &Channel::channel);
    if (queue == nil || encoder == nil || engine == nullptr || attributes == nullptr || channel == channels.end()) {
        return frame;
    }
    return color_formats.decode(engine->DynamicRangeQuality())
        .transform([&](MTLPixelFormat color) {
            const bool technical = channel->technical_color && attributes->m_nTechMask != 0U;
            const bool resolved = channel->post_processed_resolve && engine->LinearWorkflow().PostProcessFrameBufferOn();
            RasmRhinoFrame encoded = frame;
            encoded.render_encoder = (__bridge void*)encoder;
            encoded.color_pixel_formats[0] = static_cast<std::uint32_t>(color);
            encoded.color_pixel_formats[1] = static_cast<std::uint32_t>(technical ? MTLPixelFormatR8Unorm : MTLPixelFormatInvalid);
            encoded.depth_stencil_pixel_format = static_cast<std::uint32_t>(MTLPixelFormatDepth32Float_Stencil8);
            encoded.raster_sample_count = static_cast<std::uint32_t>(resolved ? NSUInteger{1} : sample_count_of(queue.device));
            return encoded;
        })
        .value_or(frame);
}

auto lights_of(const CRhinoDisplayEngine& engine) -> std::vector<ON_Light> {
    return std::views::indices(engine.LightCount()) | std::views::filter([&engine](int index) { return engine.GetLight(index) != nullptr; })
           | std::views::transform([&engine](int index) { return *engine.GetLight(index); }) | std::ranges::to<std::vector>();
}

auto replace_lights(CRhinoDisplayEngine& engine, std::span<const ON_Light> lights) -> void {
    engine.ClearLights();
    for (const ON_Light& light : lights) {
        engine.AddLight(light);
    }
}

auto prior_of(const CRhinoDisplayEngine& engine, const CDisplayPipelineAttributes& attributes, bool projected, std::optional<std::span<const ON_Light>> lights, bool clears_depth)
    -> std::unique_ptr<RasmRhinoPriorFrame> {
    return std::make_unique<RasmRhinoPriorFrame>(RasmRhinoPriorFrame{
        .attributes = attributes,
        .lights = lights.transform([&engine](std::span<const ON_Light>) { return lights_of(engine); }),
        .projection = projected,
        .depth = clears_depth,
    });
}

auto reset(CRhinoDisplayPipeline& pipeline, CRhinoDisplayEngine& engine, CDisplayPipelineAttributes& attributes, const RasmRhinoPriorFrame& prior) -> void {
    if (prior.lights) {
        replace_lights(engine, *prior.lights);
    }
    if (prior.projection) {
        pipeline.PopProjection();
    }
    attributes = prior.attributes;
}

auto enter(CRhinoDisplayPipeline& pipeline, CRhinoDisplayEngine& engine, std::optional<const ON_Viewport&> projection, std::optional<std::span<const ON_Light>> lights, bool clears_depth) -> void {
    if (projection) {
        pipeline.PushProjection(*projection);
    }
    if (lights) {
        replace_lights(engine, *lights);
    }
    if (clears_depth) {
        engine.ClearDepthBuffer();
    }
}

}

auto light_list_of(const ON_SimpleArray<ON_Geometry*>& geometry) -> std::expected<std::vector<ON_Light>, Refusal> {
    return elements_of(geometry.Array(), static_cast<std::size_t>(geometry.Count())).and_then([](std::span<ON_Geometry* const> elements) {
        return decode_each(elements, [](const ON_Geometry* element) {
            return present(element, Refusal::Invalid).and_then([](const ON_Geometry& held) { return cast<ON_Light>(held); }).transform([](const ON_Light& light) { return light; });
        });
    });
}

auto frame_of(CRhinoDisplayPipeline& pipeline, double tolerance) -> RasmRhinoFrame {
    const std::optional<double> thickness = thickness_of(pipeline);
    const id<MTLCommandQueue> queue = pipeline.GetMetalCommandQueue();
    return pass_of(pipeline,
                   queue,
                   RasmRhinoFrame{
                       .thickness_scale = thickness.value_or(0.0),
                       .print_info = CRhinoPrintInfo::GetActiveDrawPrintInfo(),
                       .command_queue = (__bridge void*)queue,
                       .render_encoder = nullptr,
                       .color_pixel_formats = {},
                       .depth_stencil_pixel_format = 0U,
                       .raster_sample_count = 0U,
                       .flags = std::ranges::fold_left(
                           queries,
                           flag_of(thickness.has_value(), RasmRhinoFrameFlagBitsThickDisplayActive)
                               | flag_of(pipeline.IsDisplayPrecisionErrorGreaterThan(tolerance), RasmRhinoFrameFlagBitsDisplayPrecisionErrorGreater),
                           [&pipeline](RasmRhinoFrameFlags flags, const Row<RasmRhinoFrameFlagBits, Query>& query) { return flags | flag_of(std::invoke(query.sdk, pipeline), query.face); }),
                   });
}

auto push(CRhinoDisplayPipeline& pipeline, std::optional<const ON_Viewport&> projection, std::optional<std::span<const ON_Light>> lights, bool clears_depth)
    -> std::expected<std::unique_ptr<RasmRhinoPriorFrame>, Refusal> {
    return present(pipeline.Engine(), Refusal::Declined).and_then([&](CRhinoDisplayEngine& engine) {
        return present(pipeline.m_pDisplayAttrs, Refusal::Declined)
            .and_then([&](const CDisplayPipelineAttributes& attributes) {
                return require(!clears_depth || (pipeline.CanSaveDepthBuffer() && pipeline.SaveDepthBuffer()), Refusal::Unsupported).transform([&] {
                    return prior_of(engine, attributes, projection.has_value(), lights, clears_depth);
                });
            })
            .transform([&](std::unique_ptr<RasmRhinoPriorFrame> prior) {
                enter(pipeline, engine, projection, lights, clears_depth);
                return prior;
            });
    });
}

auto pop(CRhinoDisplayPipeline& pipeline, std::unique_ptr<RasmRhinoPriorFrame> prior) -> std::expected<void, Refusal> {
    return present(pipeline.Engine(), Refusal::Declined).and_then([&](CRhinoDisplayEngine& engine) {
        return present(pipeline.m_pDisplayAttrs, Refusal::Declined).and_then([&](CDisplayPipelineAttributes& attributes) {
            const bool restored = !prior->depth || pipeline.RestoreDepthBuffer();
            reset(pipeline, engine, attributes, *prior);
            return require(restored, Refusal::Declined);
        });
    });
}

auto restore(CRhinoDisplayPipeline& pipeline, std::unique_ptr<RasmRhinoPriorFrame> prior) -> void {
    CRhinoDisplayEngine* const engine = pipeline.Engine();
    CDisplayPipelineAttributes* const attributes = pipeline.m_pDisplayAttrs;
    if (engine == nullptr || attributes == nullptr) {
        return;
    }
    if (prior->depth) {
        pipeline.RestoreDepthBuffer();
    }
    reset(pipeline, *engine, *attributes, *prior);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_display_frame_read(void* _Nonnull pipeline, double tolerance, RasmRhinoFrame* _Nonnull frame) noexcept {
    return status_of(positive(tolerance).transform([pipeline](double held) { return frame_of(*static_cast<CRhinoDisplayPipeline*>(pipeline), held); }), *frame);
}

extern "C" RasmRhinoStatus
rasm_rhino_display_frame_push(void* _Nonnull pipeline, const void* _Nullable projection, const void* _Nullable lights, uint8_t clears_depth, RasmRhinoPriorFrame* _Nullable* _Nonnull prior) noexcept {
    const auto listed = lights == nullptr
                            ? std::expected<std::optional<std::vector<ON_Light>>, Refusal>{std::nullopt}
                            : light_list_of(*static_cast<const ON_SimpleArray<ON_Geometry*>*>(lights)).transform([](std::vector<ON_Light> list) { return std::optional{std::move(list)}; });
    return status_of(listed.and_then([pipeline, projection, clears_depth](const std::optional<std::vector<ON_Light>>& list) {
        return push(*static_cast<CRhinoDisplayPipeline*>(pipeline),
                    projection == nullptr ? std::nullopt : std::optional<const ON_Viewport&>{*static_cast<const ON_Viewport*>(projection)},
                    list.transform([](const std::vector<ON_Light>& held) { return std::span<const ON_Light>{held}; }),
                    clears_depth != 0U);
    }),
                     *prior);
}

extern "C" RasmRhinoStatus rasm_rhino_display_frame_pop(void* _Nonnull pipeline, RasmRhinoPriorFrame* _Nonnull prior) noexcept {
    return status_of(pop(*static_cast<CRhinoDisplayPipeline*>(pipeline), std::unique_ptr<RasmRhinoPriorFrame>{prior}));
}

}
