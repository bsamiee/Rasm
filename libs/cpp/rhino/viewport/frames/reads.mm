#include "rhino/viewport/frames/reads.h"

#import <Metal/MTLPixelFormat.h>
#include <magic_enum/magic_enum_bitwise.hpp>

#include <algorithm>
#include <array>
#include <cstdint>
#include <optional>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"

namespace rhino::viewport {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Pass {
    UINT channel;
    rasm_rhino_frame_flags frame;
    bool resolves{};
    bool technical{};
};

struct Attachments {
    void* render_encoder;
    MTLPixelFormat color;
    MTLPixelFormat technical_color;
    MTLPixelFormat depth;
    MTLPixelFormat stencil;
    NSUInteger samples;
};

// --- [TABLES] --------------------------------------------------------------------------

constexpr auto passes = std::to_array<Pass>(
    {{.channel = CSupportChannels::SC_PREDRAWOBJECTS, .frame = rasm_rhino_frame_flags_none, .technical = true},
        {.channel = CSupportChannels::SC_POSTDRAWOBJECTS, .frame = rasm_rhino_frame_flags_none},
        {.channel = CSupportChannels::SC_DRAWFOREGROUND, .frame = rasm_rhino_frame_flags_none},
        {.channel = CSupportChannels::SC_POSTPROCESSFRAMEBUFFER, .frame = rasm_rhino_frame_flags_none, .resolves = true},
        {.channel = CSupportChannels::SC_DRAWOVERLAY, .frame = rasm_rhino_frame_flags_none, .resolves = true},
        {.channel = CSupportChannels::SC_DRAWOVERLAY, .frame = rasm_rhino_frame_flags_overlay_redraw, .technical = true}});

constexpr values::Correspondence color_formats{
    values::Row{.encoded = CRhinoDisplayEngine::EDynamicRange::DR_STANDARD, .decoded = MTLPixelFormatRGBA8Unorm},
    values::Row{.encoded = CRhinoDisplayEngine::EDynamicRange::DR_MEDIUM, .decoded = MTLPixelFormatRGBA16Float},
    values::Row{.encoded = CRhinoDisplayEngine::EDynamicRange::DR_HIGH, .decoded = MTLPixelFormatRGBA32Float}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto attachments_of(CRhinoDisplayPipeline& pipeline, rasm_rhino_frame_flags frame) -> std::optional<Attachments> {
    void* const encoder = (__bridge void*)pipeline.GetMetalRenderCommandEncoder();
    const CRhinoDisplayEngine* const engine = pipeline.Engine();
    const CDisplayPipelineAttributes* const attributes = pipeline.DisplayAttrs();
    const CChannelAttributes* const active = pipeline.ChannelAttrs();
    const auto pass = active == nullptr ? passes.end() : std::ranges::find_if(passes, [active, frame](const Pass& row) { return row.channel == active->m_nActiveChannel && row.frame == frame; });
    return encoder == nullptr || engine == nullptr || attributes == nullptr || pass == passes.end()
               ? std::nullopt
               : color_formats.decode(engine->DynamicRangeQuality())
                     .transform([&](MTLPixelFormat color) {
                         const bool resolved = pass->resolves && engine->LinearWorkflow().PostProcessFrameBufferOn();
                         return std::optional{Attachments{
                             .render_encoder = encoder,
                             .color = color,
                             .technical_color = pass->technical && attributes->m_nTechMask != 0U ? MTLPixelFormatR8Unorm : MTLPixelFormatInvalid,
                             .depth = MTLPixelFormatDepth32Float_Stencil8,
                             .stencil = resolved ? MTLPixelFormatInvalid : MTLPixelFormatDepth32Float_Stencil8,
                             .samples = resolved ? 1U : static_cast<NSUInteger>(RhinoApp().AppSettings().DisplaySettings().m_MsaaSampleCount)
                         }};
                     })
                     .value_or(std::nullopt);
}

auto frame_of(CRhinoDisplayPipeline& pipeline, double tolerance) -> rasm_rhino_frame {
    using magic_enum::bitwise_operators::operator|;
    double thickness = 0.0;
    const CRhinoViewport* const viewport = pipeline.GetRhinoVP();
    const bool thick = viewport != nullptr && viewport->IsThickDisplayActive(&thickness);
    const CChannelAttributes* const active = pipeline.ChannelAttrs();
    const auto frame = pipeline.InQuickDrawSurface()                         ? rasm_rhino_frame_flags_auxiliary_pass
                       : active != nullptr && !active->m_bFramebufferCleared ? rasm_rhino_frame_flags_overlay_redraw
                                                                             : rasm_rhino_frame_flags_none;
    const auto attachments = attachments_of(pipeline, frame).value_or(Attachments{});
    return {
        .thickness_scale = thick ? thickness : 0.0,
        .print_info = CRhinoPrintInfo::GetActiveDrawPrintInfo(),
        .device = (__bridge void*)pipeline.GetMetalDevice(),
        .command_queue = (__bridge void*)pipeline.GetMetalCommandQueue(),
        .render_encoder = attachments.render_encoder,
        .color_pixel_formats = {static_cast<std::uint32_t>(attachments.color), static_cast<std::uint32_t>(attachments.technical_color)},
        .depth_pixel_format = static_cast<std::uint32_t>(attachments.depth),
        .stencil_pixel_format = static_cast<std::uint32_t>(attachments.stencil),
        .raster_sample_count = static_cast<std::uint32_t>(attachments.samples),
        .serial = CRhinoDisplayPipeline::DrawFrameBufferSerialNumber(),
        .stereo_eye = static_cast<std::uint32_t>(pipeline.ActiveStereoProjection()),
        .flags = (thick ? rasm_rhino_frame_flags_thick_display_active : rasm_rhino_frame_flags_none)
                 | (pipeline.IsDisplayPrecisionErrorGreaterThan(tolerance) ? rasm_rhino_frame_flags_display_precision_error_greater : rasm_rhino_frame_flags_none)
                 | (pipeline.RequiresCompleteDraw() ? rasm_rhino_frame_flags_requires_complete_draw : rasm_rhino_frame_flags_none)
                 | frame
    };
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_frame_read(void* pipeline, double tolerance, rasm_rhino_frame* frame) noexcept {
    return values::boundary(values::borrowed(frame),
        [pipeline, tolerance] { return values::build_from(frame_of, values::present(static_cast<CRhinoDisplayPipeline*>(pipeline), values::Rhino_error::invalid), values::positive(tolerance)); });
}

}
