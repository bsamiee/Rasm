#include "rhino/viewport/frames.h"

#import <Metal/MTLPixelFormat.h>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_bitwise.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/buffers.h"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"
#include "rhino/values/pixels.h"
#include "rhino/viewport/displays.hpp"

// --- [MODELS] --------------------------------------------------------------------------

struct rhino_prior_frame {
    std::reference_wrapper<CRhinoDisplayPipeline> pipeline;
    std::optional<CDisplayPipelineAttributes> attributes{};
    std::optional<std::vector<ON_Light>> lights{};
    std::optional<bool> clipping{};
    bool projection{};
    bool depth{};
    bool back_buffer{};
    bool color_write{};
};

namespace rhino::viewport {

auto draw_mask(CRhinoDisplayPipeline& pipeline, CRhinoDib& drawn, const CDisplayPipelineAttributes& attributes, ON_2iSize size, const rhino_frame_mask& request)
    -> std::expected<void, values::Rhino_error> {
    const bool wires = request.kind == rhino_frame_image_kind_wires_alpha || request.kind == rhino_frame_image_kind_wires;
    const auto dimensions = values::require(size.cx > 0 && size.cy > 0 && (!wires || request.scale > 0)
                                                && static_cast<std::uint64_t>(size.cx) * static_cast<std::uint64_t>(size.cy) <= std::numeric_limits<DWORD>::max() / sizeof(std::uint32_t),
        values::Rhino_error::out_of_range);
    return dimensions
        .and_then([&] -> std::expected<void, values::Rhino_error> {
            const auto mask = values::color_of(request.mask);
            const auto background = values::color_of(request.background);
            const auto rendered = [](bool ok) static { return values::require(ok, values::Rhino_error::declined); };
            const auto unsupported = [] static { return values::require(false, values::Rhino_error::unsupported); };
            return values::visit_enumerator(request.kind,
                values::Overloaded{
                    [&](magic_enum::enum_constant<rhino_frame_image_kind_wires_alpha>) {
                        return rendered(pipeline.GetWiresAlphaMask(drawn, size.cx, size.cy, attributes, request.scale, mask, background));
                    },
                    [&](magic_enum::enum_constant<rhino_frame_image_kind_objects_alpha>) { return rendered(pipeline.GetObjectsAlphaMask(drawn, size.cx, size.cy, attributes, mask, background)); },
                    [&](magic_enum::enum_constant<rhino_frame_image_kind_wires>) { return rendered(pipeline.GetWiresMask(drawn, size.cx, size.cy, attributes, request.scale, background)); },
                    [&](magic_enum::enum_constant<rhino_frame_image_kind_specular>) { return rendered(pipeline.GetSpecularMask(drawn, size.cx, size.cy, attributes, request.ignores_transparency)); },
                    [&](magic_enum::enum_constant<rhino_frame_image_kind_depth>) { return unsupported(); },
                    [&](magic_enum::enum_constant<rhino_frame_image_kind_selection>) { return unsupported(); }
                });
        })
        .and_then([&] { return values::require(drawn.Width() == size.cx && (drawn.Height() == size.cy || drawn.Height() == -size.cy), values::Rhino_error::mismatched); });
}

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FRAMES]

constexpr auto color_format(CRhinoDisplayEngine::EDynamicRange range) noexcept -> MTLPixelFormat {
    using enum CRhinoDisplayEngine::EDynamicRange;
    switch (range) {
    case DR_STANDARD:
        return MTLPixelFormatRGBA8Unorm;
    case DR_MEDIUM:
        return MTLPixelFormatRGBA16Float;
    case DR_HIGH:
        return MTLPixelFormatRGBA32Float;
    }
    return MTLPixelFormatInvalid;
}

auto frame_of(CRhinoDisplayPipeline& pipeline, double tolerance) -> rhino_frame {
    using magic_enum::bitwise_operators::operator|;
    const auto thickness = values::borrowed(pipeline.GetRhinoVP()).and_then([](const CRhinoViewport& viewport) static {
        double scale = 0.0;
        return viewport.IsThickDisplayActive(&scale) ? std::optional{scale} : std::nullopt;
    });
    const auto channel = values::borrowed(pipeline.ChannelAttrs());
    const bool auxiliary = pipeline.InQuickDrawSurface();
    const bool overlay = channel && !channel->m_bFramebufferCleared;
    const UINT stage = channel.transform([](const CChannelAttributes& active) static { return active.m_nActiveChannel; }).value_or(0U);
    const bool late = stage == CSupportChannels::SC_POSTPROCESSFRAMEBUFFER || stage == CSupportChannels::SC_DRAWOVERLAY;
    const bool main = stage == CSupportChannels::SC_PREDRAWOBJECTS || stage == CSupportChannels::SC_POSTDRAWOBJECTS || stage == CSupportChannels::SC_DRAWFOREGROUND;
    const auto engine = values::borrowed(pipeline.Engine());
    const auto attributes = values::borrowed(pipeline.DisplayAttrs());
    const auto color = engine.transform([](const CRhinoDisplayEngine& drawing) static { return color_format(drawing.DynamicRangeQuality()); }).value_or(MTLPixelFormatInvalid);
    const bool supported = !auxiliary && (overlay ? stage == CSupportChannels::SC_DRAWOVERLAY : main || late) && attributes && color != MTLPixelFormatInvalid;
    void* const encoder = supported ? (__bridge void*)pipeline.GetMetalRenderCommandEncoder() : nullptr;
    const bool resolved =
        encoder != nullptr && !overlay && late && engine.transform([](const CRhinoDisplayEngine& drawing) static { return drawing.LinearWorkflow().PostProcessFrameBufferOn(); }).value_or(false);
    const bool technical = encoder != nullptr && (overlay || stage == CSupportChannels::SC_PREDRAWOBJECTS)
                           && attributes.transform([](const CDisplayPipelineAttributes& style) static { return CRhinoDisplayAttrsMgr::IsTechnicalMode(&style); }).value_or(false);
    return {
        .thickness_scale = thickness.value_or(0.0),
        .print_info = CRhinoPrintInfo::GetActiveDrawPrintInfo(),
        .device = (__bridge void*)pipeline.GetMetalDevice(),
        .command_queue = (__bridge void*)pipeline.GetMetalCommandQueue(),
        .render_encoder = encoder,
        .color_pixel_formats = {static_cast<std::uint32_t>(encoder != nullptr ? color : MTLPixelFormatInvalid), static_cast<std::uint32_t>(technical ? MTLPixelFormatR8Unorm : MTLPixelFormatInvalid)},
        .depth_pixel_format = static_cast<std::uint32_t>(encoder != nullptr ? MTLPixelFormatDepth32Float_Stencil8 : MTLPixelFormatInvalid),
        .stencil_pixel_format = static_cast<std::uint32_t>(encoder != nullptr && !resolved ? MTLPixelFormatDepth32Float_Stencil8 : MTLPixelFormatInvalid),
        .raster_sample_count = encoder == nullptr ? 0U
                               : resolved         ? 1U
                                                  : static_cast<std::uint32_t>(RhinoApp().AppSettings().DisplaySettings().m_MsaaSampleCount),
        .serial = CRhinoDisplayPipeline::DrawFrameBufferSerialNumber(),
        .stereo_eye = static_cast<std::uint32_t>(pipeline.ActiveStereoProjection()),
        .frames_per_second = pipeline.GetFramesPerSecond(),
        .flags = (thickness ? rhino_frame_flags_thick_display_active : rhino_frame_flags_none)
                 | (pipeline.IsDisplayPrecisionErrorGreaterThan(tolerance) ? rhino_frame_flags_display_precision_error_greater : rhino_frame_flags_none)
                 | (pipeline.RequiresCompleteDraw() ? rhino_frame_flags_requires_complete_draw : rhino_frame_flags_none)
                 | (auxiliary  ? rhino_frame_flags_auxiliary_pass
                     : overlay ? rhino_frame_flags_overlay_redraw
                               : rhino_frame_flags_none),
        .reserved = 0U
    };
}

// --- [IMAGES]

auto mode_attributes(const rhino_uuid& mode) {
    return values::require_main_thread().and_then([&mode] { return values::display_attributes_of(mode); });
}

auto read_image(CRhinoDisplayPipeline& pipeline, const rhino_frame_image& image, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    CRhinoDib drawn;
    const auto deliver = [&](CRhinoDib& source) {
        return values::read_dib_pixels(source, [&](const rhino_pixels& block) -> std::expected<void, values::Rhino_error> {
            values::deliver(receiver, std::views::single(block));
            return {};
        });
    };
    const auto rendered = [&](rhino_frame_image_kind kind) -> std::expected<std::reference_wrapper<CRhinoDib>, values::Rhino_error> {
        switch (kind) {
        case rhino_frame_image_kind_depth:
            return values::require(pipeline.CopyDepthBufferTo(drawn, true, image.inverts_depth), values::Rhino_error::declined).transform([&] { return std::ref(drawn); });
        case rhino_frame_image_kind_selection:
            return values::require(!pipeline.GeneratingSelectionMap(), values::Rhino_error::declined).and_then([&pipeline] {
                return values::present(pipeline.GetSelectionMap(), values::Rhino_error::declined);
            });
        case rhino_frame_image_kind_wires_alpha:
        case rhino_frame_image_kind_objects_alpha:
        case rhino_frame_image_kind_wires:
        case rhino_frame_image_kind_specular:
            return (image.mode == nullptr ? values::present(pipeline.DisplayAttrs(), values::Rhino_error::declined) : mode_attributes(*image.mode))
                .and_then([&](const CDisplayPipelineAttributes& attributes) {
                    const rhino_frame_mask mask{
                        .kind = kind, .scale = image.scale, .mask = image.mask, .background = image.background, .ignores_transparency = image.ignores_transparency, .reserved = {}
                    };
                    return draw_mask(pipeline, drawn, attributes, {image.width, image.height}, mask);
                })
                .transform([&] { return std::ref(drawn); });
        }
        return std::unexpected{values::Rhino_error::unsupported};
    };
    return values::enumerator_of(image.kind).and_then(rendered).and_then(deliver);
}

// --- [SCOPES]

auto replace_lights(CRhinoDisplayEngine& engine, const std::ranges::input_range auto& lights) -> void {
    engine.ClearLights();
    std::ranges::for_each(lights, [&engine](const ON_Light& light) { engine.AddLight(light); });
}

auto set_clipping(CRhinoDisplayPipeline& pipeline, const CRhinoDisplayEngine& engine, bool enabled) -> std::expected<void, values::Rhino_error> {
    pipeline.EnableClippingPlanes(enabled);
    return values::require(engine.UseClipPlanes() == enabled || engine.ClipPlaneCount() == 0, values::Rhino_error::declined);
}

template <std::invocable Action>
auto apply_when(bool active, Action action) noexcept -> std::expected<void, values::Rhino_error> {
    return active ? values::unpooled_catch(values::outcome_of, [&] { return values::build_from(std::move(action)); }) : std::expected<void, values::Rhino_error>{};
}

template <typename Value, std::invocable<const Value&> Action>
auto apply_when(const std::optional<Value>& held, Action action) noexcept -> std::expected<void, values::Rhino_error> {
    return apply_when(held.has_value(), [&] { return std::invoke(action, *held); });
}

auto restore(const rhino_prior_frame& frame) noexcept -> std::expected<void, values::Rhino_error> {
    CRhinoDisplayPipeline& pipeline = frame.pipeline.get();
    const auto engine = values::present(pipeline.Engine(), values::Rhino_error::declined);
    return values::each(
        std::array{
            apply_when(frame.attributes,
                [&](const CDisplayPipelineAttributes& prior) {
                    return values::present(pipeline.m_pDisplayAttrs, values::Rhino_error::declined).transform([&prior](CDisplayPipelineAttributes& target) { target = prior; });
                }),
            apply_when(frame.color_write, [&] { return engine.transform([](CRhinoDisplayEngine& held) static { held.PopColorWriting(); }); }),
            apply_when(frame.clipping, [&](bool enabled) { return engine.and_then([&](const CRhinoDisplayEngine& held) { return set_clipping(pipeline, held, enabled); }); }),
            apply_when(frame.lights, [&](const std::vector<ON_Light>& prior) { return engine.transform([&prior](CRhinoDisplayEngine& held) { replace_lights(held, prior); }); }),
            apply_when(frame.projection, [&] { pipeline.PopProjection(); }),
            apply_when(frame.depth, [&] { return values::require(pipeline.RestoreDepthBuffer(), values::Rhino_error::declined); }),
            apply_when(frame.back_buffer, [&] { return values::require(pipeline.RestoreBackBuffer(), values::Rhino_error::declined); })
        },
        std::identity{});
}

auto push_frame(CRhinoDisplayPipeline& pipeline, const rhino_frame_projection& change) -> std::expected<std::unique_ptr<rhino_prior_frame>, values::Rhino_error> {
    const auto projection = values::borrowed(static_cast<const ON_Viewport*>(change.projection));
    const auto lights = values::borrowed(static_cast<const ON_SimpleArray<ON_Geometry*>*>(change.lights));
    const auto attributes = values::borrowed(pipeline.DisplayAttrs());
    const auto set = [&change](rhino_frame_push_flags flag) { return magic_enum::enum_flags_test(change.flags, flag); };
    const bool saves_attributes = set(rhino_frame_push_flags_saves_attributes);
    const bool saves_back = set(rhino_frame_push_flags_saves_back_buffer);
    const bool saves_depth = set(rhino_frame_push_flags_clears_depth);
    const bool clears_in_place = set(rhino_frame_push_flags_clears_depth_in_place);
    return values::flag_set_of(change.flags)
        .and_then([&](rhino_frame_push_flags) { return values::require(!saves_depth || !clears_in_place, values::Rhino_error::invalid); })
        .and_then([&] { return values::require(!saves_attributes || attributes, values::Rhino_error::declined); })
        .and_then([&] {
            return values::build_from(
                [&](CRhinoDisplayEngine& engine, const std::optional<std::vector<std::reference_wrapper<const ON_Light>>>& replacement) {
                    auto frame = std::make_unique<rhino_prior_frame>(
                        std::ref(pipeline), saves_attributes ? attributes.transform([](const CDisplayPipelineAttributes& prior) static { return CDisplayPipelineAttributes{prior}; }) : std::nullopt);
                    const auto save = [&](bool requested, bool& acquired, auto operation) {
                        return apply_when(requested, [&] { return values::require(std::invoke(operation, pipeline), values::Rhino_error::unsupported).transform([&] { acquired = true; }); });
                    };
                    return values::require(!saves_depth || pipeline.CanSaveDepthBuffer(), values::Rhino_error::unsupported)
                        .and_then([&] { return save(saves_back, frame->back_buffer, &CRhinoDisplayPipeline::SaveBackBuffer); })
                        .and_then([&] { return save(saves_depth, frame->depth, &CRhinoDisplayPipeline::SaveDepthBuffer); })
                        .and_then([&] {
                            return apply_when(projection, [&](const ON_Viewport& viewport) {
                                pipeline.PushProjection(viewport);
                                frame->projection = true;
                            });
                        })
                        .and_then([&] {
                            return apply_when(replacement, [&](const auto& held) {
                                const auto light = [&engine](int index) { return values::borrowed(engine.GetLight(index)); };
                                frame->lights = std::views::indices(engine.LightCount()) | std::views::transform(light) | std::views::join | std::ranges::to<std::vector>();
                                replace_lights(engine, held);
                            });
                        })
                        .and_then([&] {
                            return apply_when(values::borrowed(change.clipping), [&](bool enabled) {
                                frame->clipping = engine.UseClipPlanes();
                                return set_clipping(pipeline, engine, enabled);
                            });
                        })
                        .and_then([&] {
                            return apply_when(set(rhino_frame_push_flags_disables_color_write), [&] {
                                engine.PushColorWriting(false);
                                frame->color_write = true;
                            });
                        })
                        .and_then([&] { return apply_when(saves_depth || clears_in_place, [&] { engine.ClearDepthBuffer(); }); })
                        .or_else([&](values::Rhino_error reason) { return restore(*frame).and_then([reason] -> std::expected<void, values::Rhino_error> { return std::unexpected{reason}; }); })
                        .transform([&frame] { return std::move(frame); });
                },
                values::present(pipeline.Engine(), values::Rhino_error::declined),
                values::decode_optional(lights, values::light_list_of));
        });
}

auto draw_nested(CRhinoDisplayPipeline& pipeline, std::optional<const rhino_uuid&> mode, CSupportChannels channels, int level, bool active) -> std::expected<void, values::Rhino_error> {
    const auto drawn = [&](CDisplayPipelineAttributes& used) {
        return values::require(pipeline.DrawNestedFrame(&used, pipeline.m_pChannelAttrs, channels, level, active), values::Rhino_error::declined);
    };
    return mode ? mode_attributes(*mode).and_then([&drawn](const CDisplayPipelineAttributes& found) {
        CDisplayPipelineAttributes stated{found};
        return drawn(stated);
    })
                : values::present(pipeline.m_pDisplayAttrs, values::Rhino_error::declined).and_then(drawn);
}

auto draw_captured(CRhinoDisplayPipeline& pipeline, const ON_Viewport& destination) -> std::expected<void, values::Rhino_error> {
    return values::present(pipeline.Engine(), values::Rhino_error::declined).and_then([&](CRhinoDisplayEngine& engine) {
        return values::require(engine.CaptureFrame(pipeline.VP()) && engine.DrawCapturedFrame(destination), values::Rhino_error::unsupported);
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [READS]

extern "C" rhino_status rhino_frame_read(void* pipeline, double tolerance, rhino_frame* frame) noexcept {
    return values::boundary(
        values::borrowed(frame),
        [tolerance](CRhinoDisplayPipeline& target) { return values::all(values::require_main_thread(), values::positive(tolerance)).transform([&] { return frame_of(target, tolerance); }); },
        values::borrowed(static_cast<CRhinoDisplayPipeline*>(pipeline)));
}

extern "C" rhino_status rhino_frame_image_read(void* pipeline, const rhino_frame_image* image, rhino_rows pixels) noexcept {
    return values::boundary(read_image, values::borrowed(static_cast<CRhinoDisplayPipeline*>(pipeline)), values::borrowed(image), values::receiver_of(pixels));
}

// --- [SCOPES]

extern "C" rhino_status rhino_frame_push(void* pipeline, const rhino_frame_scope* scope, rhino_prior_frame* _Nullable* _Nonnull prior) noexcept {
    return values::boundary(
        values::borrowed(prior),
        [](CRhinoDisplayPipeline& target, const rhino_frame_scope& stated) {
            const auto no_prior = [] static { return std::unique_ptr<rhino_prior_frame>{}; };
            return values::visit_enumerator(stated.kind,
                values::Overloaded{
                    [&](magic_enum::enum_constant<rhino_frame_scope_kind_projection>) { return push_frame(target, stated.data.projection); },
                    [&](magic_enum::enum_constant<rhino_frame_scope_kind_nested>) {
                        return draw_nested(target, values::borrowed(stated.data.nested.mode), CSupportChannels{stated.data.nested.channels}, stated.data.nested.level, stated.data.nested.active)
                            .transform(no_prior);
                    },
                    [&](magic_enum::enum_constant<rhino_frame_scope_kind_captured>) {
                        return values::as<ON_Viewport>(stated.data.captured).and_then([&target](const ON_Viewport& destination) { return draw_captured(target, destination); }).transform(no_prior);
                    }
                });
        },
        values::borrowed(static_cast<CRhinoDisplayPipeline*>(pipeline)),
        values::borrowed(scope));
}

extern "C" rhino_status rhino_frame_pop(void* pipeline, rhino_prior_frame* _Nullable prior) noexcept {
    return values::boundary([pipeline, prior] {
        return values::borrowed(prior)
            .transform([pipeline](rhino_prior_frame& saved) {
                return values::require(&saved.pipeline.get() == pipeline, values::Rhino_error::mismatched).and_then([&saved] {
                    const std::unique_ptr<rhino_prior_frame> owned{&saved};
                    return restore(*owned);
                });
            })
            .value_or(std::expected<void, values::Rhino_error>{});
    });
}

}
