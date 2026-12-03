#import <Metal/MTLDevice.h>
#import <Metal/MTLPixelFormat.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/display/display.h"
#include "rhino/display/state.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/status.hpp"

// --- [MODELS] --------------------------------------------------------------------------

struct RasmRhinoPriorFrame {
    std::optional<CDisplayPipelineAttributes> attributes;
    rasm::rhino::display::Pushed pushed;
};

namespace rasm::rhino::display {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Channel {
    UINT channel;
    bool technical_color{};
    bool post_processed_resolve{};
};

// --- [TABLES] --------------------------------------------------------------------------

constexpr auto channels = std::to_array<Channel>({
    {.channel = CSupportChannels::SC_PREDRAWOBJECTS, .technical_color = true},
    {.channel = CSupportChannels::SC_POSTDRAWOBJECTS},
    {.channel = CSupportChannels::SC_DRAWFOREGROUND},
    {.channel = CSupportChannels::SC_DRAWOVERLAY, .post_processed_resolve = true},
});

constexpr Correspondence color_formats{
    Row{.encoded = CRhinoDisplayEngine::EDynamicRange::DR_STANDARD, .decoded = MTLPixelFormatRGBA8Unorm},
    Row{.encoded = CRhinoDisplayEngine::EDynamicRange::DR_MEDIUM, .decoded = MTLPixelFormatRGBA16Float},
    Row{.encoded = CRhinoDisplayEngine::EDynamicRange::DR_HIGH, .decoded = MTLPixelFormatRGBA32Float},
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto frame_of(CRhinoDisplayPipeline& pipeline, double tolerance) -> RasmRhinoFrame {
    double thickness = 0.0;
    const CRhinoViewport* const viewport = pipeline.GetRhinoVP();
    const bool thick = viewport != nullptr && viewport->IsThickDisplayActive(&thickness);
    void* const encoder = (__bridge void*)pipeline.GetMetalRenderCommandEncoder();
    const id<MTLDevice> device = pipeline.GetMetalDevice();
    const CRhinoDisplayEngine* const engine = pipeline.Engine();
    const CDisplayPipelineAttributes* const attributes = pipeline.DisplayAttrs();
    const CChannelAttributes* const active = pipeline.ChannelAttrs();
    const auto channel = active == nullptr ? channels.end() : std::ranges::find(channels, active->m_nActiveChannel, &Channel::channel);
    const RasmRhinoFrame frame{
        .thickness_scale = thick ? thickness : 0.0,
        .print_info = CRhinoPrintInfo::GetActiveDrawPrintInfo(),
        .command_queue = (__bridge void*)pipeline.GetMetalCommandQueue(),
        .render_encoder = nullptr,
        .color_pixel_formats = {},
        .depth_stencil_pixel_format = 0U,
        .raster_sample_count = 0U,
        .flags = flag_of(thick, RasmRhinoFrameFlagBitsThickDisplayActive) | flag_of(pipeline.IsDisplayPrecisionErrorGreaterThan(tolerance), RasmRhinoFrameFlagBitsDisplayPrecisionErrorGreater),
    };
    return encoder == nullptr || device == nil || engine == nullptr || attributes == nullptr || channel == channels.end()
               ? frame
               : color_formats.decode(engine->DynamicRangeQuality())
                     .transform([&](MTLPixelFormat color) {
                         const bool resolved = channel->post_processed_resolve && engine->LinearWorkflow().PostProcessFrameBufferOn();
                         const std::array<NSUInteger, 3> counts{static_cast<NSUInteger>(RhinoApp().AppSettings().DisplaySettings().m_MsaaSampleCount), 4U, 2U};
                         const auto supported =
                             resolved ? counts.end() : std::ranges::find_if(counts, [device](NSUInteger count) { return static_cast<bool>([device supportsTextureSampleCount:count]); });
                         RasmRhinoFrame encoded = frame;
                         encoded.render_encoder = encoder;
                         encoded.color_pixel_formats[0] = static_cast<std::uint32_t>(color);
                         encoded.color_pixel_formats[1] = static_cast<std::uint32_t>(channel->technical_color && attributes->m_nTechMask != 0U ? MTLPixelFormatR8Unorm : MTLPixelFormatInvalid);
                         encoded.depth_stencil_pixel_format = static_cast<std::uint32_t>(MTLPixelFormatDepth32Float_Stencil8);
                         encoded.raster_sample_count = static_cast<std::uint32_t>(supported == counts.end() ? NSUInteger{1} : *supported);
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

}

auto light_list_of(const ON_SimpleArray<ON_Geometry*>& geometry) -> std::expected<std::vector<ON_Light>, Refusal> {
    return decode_each(std::span<ON_Geometry* const>{geometry}, [](const ON_Geometry* element) {
        return present(element, Refusal::Invalid).and_then([](const ON_Geometry& held) { return cast<ON_Light>(held); }).transform([](const ON_Light& light) { return light; });
    });
}

auto push(CRhinoDisplayPipeline& pipeline, std::optional<const ON_Viewport&> projection, std::optional<std::span<const ON_Light>> lights, bool clears_depth) -> std::expected<Pushed, Refusal> {
    return present(pipeline.Engine(), Refusal::Declined).and_then([&](CRhinoDisplayEngine& engine) {
        return require(!clears_depth || (pipeline.CanSaveDepthBuffer() && pipeline.SaveDepthBuffer()), Refusal::Unsupported).transform([&] {
            Pushed pushed{
                .lights = lights.transform([&engine](std::span<const ON_Light>) { return lights_of(engine); }),
                .projection = projection.has_value(),
                .depth = clears_depth,
            };
            if (projection) {
                pipeline.PushProjection(*projection);
            }
            if (lights) {
                replace_lights(engine, *lights);
            }
            if (clears_depth) {
                engine.ClearDepthBuffer();
            }
            return pushed;
        });
    });
}

auto restore(CRhinoDisplayPipeline& pipeline, const Pushed& pushed) -> void {
    CRhinoDisplayEngine* const engine = pipeline.Engine();
    if (engine == nullptr) {
        return;
    }
    if (pushed.depth) {
        pipeline.RestoreDepthBuffer();
    }
    if (pushed.lights) {
        replace_lights(*engine, *pushed.lights);
    }
    if (pushed.projection) {
        pipeline.PopProjection();
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_display_frame_read(void* pipeline, double tolerance, RasmRhinoFrame* frame) noexcept {
    return status_of(positive(tolerance).transform([pipeline](double held) { return frame_of(*static_cast<CRhinoDisplayPipeline*>(pipeline), held); }), *frame);
}

extern "C" RasmRhinoStatus
rasm_rhino_display_frame_push(void* pipeline, const void* _Nullable projection, const void* _Nullable lights, RasmRhinoFramePushFlags flags, RasmRhinoPriorFrame* _Nullable* _Nonnull prior) noexcept {
    CRhinoDisplayPipeline& target = *static_cast<CRhinoDisplayPipeline*>(pipeline);
    const CDisplayPipelineAttributes* const attributes = target.m_pDisplayAttrs;
    return status_of(build_from(
                         [&target, projection, attributes](RasmRhinoFramePushFlags held, const std::optional<std::vector<ON_Light>>& listed) {
                             const bool saves = has_flag(held, RasmRhinoFramePushFlagBitsSavesAttributes);
                             return require(!saves || attributes != nullptr, Refusal::Declined)
                                 .and_then([&] {
                                     return push(target,
                                                 projection == nullptr ? std::nullopt : std::optional<const ON_Viewport&>{*static_cast<const ON_Viewport*>(projection)},
                                                 listed.transform([](const std::vector<ON_Light>& list) { return std::span<const ON_Light>{list}; }),
                                                 has_flag(held, RasmRhinoFramePushFlagBitsClearsDepth));
                                 })
                                 .transform([saves, attributes](Pushed pushed) {
                                     auto owned = std::make_unique<RasmRhinoPriorFrame>(std::nullopt, std::move(pushed));
                                     if (saves) {
                                         owned->attributes.emplace(*attributes);
                                     }
                                     return owned;
                                 });
                         },
                         flag_set_of<RasmRhinoFramePushFlagBits>(flags),
                         lights == nullptr
                             ? std::expected<std::optional<std::vector<ON_Light>>, Refusal>{std::nullopt}
                             : light_list_of(*static_cast<const ON_SimpleArray<ON_Geometry*>*>(lights)).transform([](std::vector<ON_Light> list) { return std::optional{std::move(list)}; })),
                     *prior);
}

extern "C" RasmRhinoStatus rasm_rhino_display_frame_pop(void* pipeline, RasmRhinoPriorFrame* prior) noexcept {
    CRhinoDisplayPipeline& target = *static_cast<CRhinoDisplayPipeline*>(pipeline);
    const std::unique_ptr<RasmRhinoPriorFrame> adopted{prior};
    return status_of(require(target.Engine() != nullptr && (!adopted->attributes || target.m_pDisplayAttrs != nullptr), Refusal::Declined).and_then([&target, &adopted] {
        const bool restored = !std::exchange(adopted->pushed.depth, false) || target.RestoreDepthBuffer();
        restore(target, adopted->pushed);
        if (adopted->attributes) {
            *target.m_pDisplayAttrs = *adopted->attributes;
        }
        return require(restored, Refusal::Declined);
    }));
}

}
