#include "rhino/viewport/frames/reads.h"

#import <Metal/MTLPixelFormat.h>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_bitwise.hpp>

#include <array>
#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <optional>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

namespace rhino::viewport {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Stage {
    UINT channel;
    rasm_rhino_frame_flags frame;

    auto operator==(const Stage&) const -> bool = default;
};

struct Pass {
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

constexpr values::Correspondence passes{
    values::Row{.encoded = Stage{.channel = CSupportChannels::SC_PREDRAWOBJECTS, .frame = rasm_rhino_frame_flags_none}, .decoded = Pass{.technical = true}},
    values::Row{.encoded = Stage{.channel = CSupportChannels::SC_POSTDRAWOBJECTS, .frame = rasm_rhino_frame_flags_none}, .decoded = Pass{}},
    values::Row{.encoded = Stage{.channel = CSupportChannels::SC_DRAWFOREGROUND, .frame = rasm_rhino_frame_flags_none}, .decoded = Pass{}},
    values::Row{.encoded = Stage{.channel = CSupportChannels::SC_POSTPROCESSFRAMEBUFFER, .frame = rasm_rhino_frame_flags_none}, .decoded = Pass{.resolves = true}},
    values::Row{.encoded = Stage{.channel = CSupportChannels::SC_DRAWOVERLAY, .frame = rasm_rhino_frame_flags_none}, .decoded = Pass{.resolves = true}},
    values::Row{.encoded = Stage{.channel = CSupportChannels::SC_DRAWOVERLAY, .frame = rasm_rhino_frame_flags_overlay_redraw}, .decoded = Pass{.technical = true}}
};

constexpr values::Correspondence color_formats{
    values::Row{.encoded = CRhinoDisplayEngine::EDynamicRange::DR_STANDARD, .decoded = MTLPixelFormatRGBA8Unorm},
    values::Row{.encoded = CRhinoDisplayEngine::EDynamicRange::DR_MEDIUM, .decoded = MTLPixelFormatRGBA16Float},
    values::Row{.encoded = CRhinoDisplayEngine::EDynamicRange::DR_HIGH, .decoded = MTLPixelFormatRGBA32Float}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FRAMES]

auto attachments_of(CRhinoDisplayPipeline& pipeline, rasm_rhino_frame_flags frame) -> std::expected<Attachments, values::Rhino_error> {
    void* const encoder = (__bridge void*)pipeline.GetMetalRenderCommandEncoder();
    const auto engine = values::require(encoder != nullptr, values::Rhino_error::missing).and_then([&pipeline] { return values::present(pipeline.Engine(), values::Rhino_error::missing); });
    return values::build_from(
        [encoder](const CRhinoDisplayEngine& drawing, const CDisplayPipelineAttributes& attributes, MTLPixelFormat color, Pass pass) {
            const bool resolved = pass.resolves && drawing.LinearWorkflow().PostProcessFrameBufferOn();
            return Attachments{
                .render_encoder = encoder,
                .color = color,
                .technical_color = pass.technical && attributes.m_nTechMask != 0U ? MTLPixelFormatR8Unorm : MTLPixelFormatInvalid,
                .depth = MTLPixelFormatDepth32Float_Stencil8,
                .stencil = resolved ? MTLPixelFormatInvalid : MTLPixelFormatDepth32Float_Stencil8,
                .samples = resolved ? 1U : static_cast<NSUInteger>(RhinoApp().AppSettings().DisplaySettings().m_MsaaSampleCount)
            };
        },
        engine,
        values::present(pipeline.DisplayAttrs(), values::Rhino_error::missing),
        engine.and_then([](const CRhinoDisplayEngine& drawing) static { return color_formats.decode(drawing.DynamicRangeQuality()); }),
        values::present(pipeline.ChannelAttrs(), values::Rhino_error::missing).and_then([frame](const CChannelAttributes& active) {
            return passes.decode(Stage{.channel = active.m_nActiveChannel, .frame = frame});
        }));
}

auto frame_of(CRhinoDisplayPipeline& pipeline, double tolerance) -> rasm_rhino_frame {
    using magic_enum::bitwise_operators::operator|;
    const auto thickness = values::borrowed(pipeline.GetRhinoVP()).and_then([](const CRhinoViewport& viewport) static {
        double scale = 0.0;
        return viewport.IsThickDisplayActive(&scale) ? std::optional{scale} : std::nullopt;
    });
    const CChannelAttributes* const active = pipeline.ChannelAttrs();
    const auto frame = pipeline.InQuickDrawSurface()                         ? rasm_rhino_frame_flags_auxiliary_pass
                       : active != nullptr && !active->m_bFramebufferCleared ? rasm_rhino_frame_flags_overlay_redraw
                                                                             : rasm_rhino_frame_flags_none;
    const auto attachments = attachments_of(pipeline, frame).value_or(Attachments{});
    return {
        .thickness_scale = thickness.value_or(0.0),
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
        .flags = (thickness ? rasm_rhino_frame_flags_thick_display_active : rasm_rhino_frame_flags_none)
                 | (pipeline.IsDisplayPrecisionErrorGreaterThan(tolerance) ? rasm_rhino_frame_flags_display_precision_error_greater : rasm_rhino_frame_flags_none)
                 | (pipeline.RequiresCompleteDraw() ? rasm_rhino_frame_flags_requires_complete_draw : rasm_rhino_frame_flags_none)
                 | frame
    };
}

// --- [IMAGES]

auto read_image(CRhinoDisplayPipeline& pipeline, const rasm_rhino_frame_image& image, const rasm_rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    CRhinoDib drawn;
    const auto filled = [&drawn](bool answered) { return values::require(answered, values::Rhino_error::declined).transform([&drawn] { return std::ref(drawn); }); };
    const auto masked = [&](std::predicate<const CDisplayPipelineAttributes&> auto fill) {
        return values::present(static_cast<const CDisplayPipelineAttributes*>(image.attributes), values::Rhino_error::invalid).and_then([&](const CDisplayPipelineAttributes& attributes) {
            return values::require(image.width > 0 && image.height > 0 && image.scale >= 1, values::Rhino_error::out_of_range).and_then([&] { return filled(std::invoke(fill, attributes)); });
        });
    };
    return values::visit_enumerator(image.kind,
        values::Overloaded{
            [&](magic_enum::enum_constant<rasm_rhino_frame_image_kind_depth>) { return filled(pipeline.CopyDepthBufferTo(drawn, true, image.inverts_depth)); },
            [&](magic_enum::enum_constant<rasm_rhino_frame_image_kind_selection>) {
                return values::require(pipeline.CreateSelectionMap(), values::Rhino_error::declined).and_then([&pipeline] {
                    return values::present(pipeline.GetSelectionMap(), values::Rhino_error::declined);
                });
            },
            [&](magic_enum::enum_constant<rasm_rhino_frame_image_kind_wires_alpha>) {
                return masked([&](const CDisplayPipelineAttributes& attributes) {
                    return pipeline.GetWiresAlphaMask(drawn, image.width, image.height, attributes, image.scale, values::color_of(image.mask), values::color_of(image.background));
                });
            },
            [&](magic_enum::enum_constant<rasm_rhino_frame_image_kind_objects_alpha>) {
                return masked([&](const CDisplayPipelineAttributes& attributes) {
                    return pipeline.GetObjectsAlphaMask(drawn, image.width, image.height, attributes, values::color_of(image.mask), values::color_of(image.background));
                });
            },
            [&](magic_enum::enum_constant<rasm_rhino_frame_image_kind_wires>) {
                return masked(
                    [&](const CDisplayPipelineAttributes& attributes) { return pipeline.GetWiresMask(drawn, image.width, image.height, attributes, image.scale, values::color_of(image.background)); });
            },
            [&](magic_enum::enum_constant<rasm_rhino_frame_image_kind_specular>) {
                return masked([&](const CDisplayPipelineAttributes& attributes) { return pipeline.GetSpecularMask(drawn, image.width, image.height, attributes, image.ignores_transparency); });
            }
        })
        .and_then(values::pixels_of)
        .transform([&receiver](const rasm_rhino_pixels& block) { values::deliver(receiver, std::array{block}); });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_frame_read(void* pipeline, double tolerance, rasm_rhino_frame* frame) noexcept {
    return values::boundary(values::borrowed(frame),
        [pipeline, tolerance] { return values::build_from(frame_of, values::present(static_cast<CRhinoDisplayPipeline*>(pipeline), values::Rhino_error::invalid), values::positive(tolerance)); });
}

extern "C" rasm_rhino_status rasm_rhino_frame_image_read(void* pipeline, const rasm_rhino_frame_image* image, rasm_rhino_rows pixels) noexcept {
    return values::boundary([&pixels](CRhinoDisplayPipeline& target, const rasm_rhino_frame_image& stated) { return read_image(target, stated, pixels); },
        values::borrowed(static_cast<CRhinoDisplayPipeline*>(pipeline)),
        values::borrowed(image));
}

}
