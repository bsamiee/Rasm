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
    const auto stage = channel.transform([](const CChannelAttributes& active) static { return active.m_nActiveChannel; });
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

auto read_image(CRhinoDisplayPipeline& pipeline, const rhino_frame_image& image, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    CRhinoDib drawn;
    const auto filled = [&drawn](bool answered) { return values::require(answered, values::Rhino_error::declined).transform([&drawn] { return std::ref(drawn); }); };
    const auto masked = [&](std::predicate<const CDisplayPipelineAttributes&> auto fill) {
        return (image.mode == nullptr ? values::present(pipeline.DisplayAttrs(), values::Rhino_error::declined) : values::display_attributes_of(*image.mode))
            .and_then([&](const CDisplayPipelineAttributes& attributes) {
                return values::require(image.width > 0 && image.height > 0 && image.scale >= 1, values::Rhino_error::out_of_range).and_then([&] { return filled(std::invoke(fill, attributes)); });
            });
    };
    return values::visit_enumerator(image.kind,
        values::Overloaded{
            [&](magic_enum::enum_constant<rhino_frame_image_kind_depth>) { return filled(pipeline.CopyDepthBufferTo(drawn, true, image.inverts_depth)); },
            [&](magic_enum::enum_constant<rhino_frame_image_kind_selection>) {
                return values::require(pipeline.CreateSelectionMap(), values::Rhino_error::declined)
                    .and_then([&pipeline] { return values::present(pipeline.GetSelectionMap(), values::Rhino_error::declined); })
                    .transform([&drawn](const CRhinoDib& selection) {
                        drawn = selection;
                        return std::ref(drawn);
                    });
            },
            [&](magic_enum::enum_constant<rhino_frame_image_kind_wires_alpha>) {
                return masked([&](const CDisplayPipelineAttributes& attributes) {
                    return pipeline.GetWiresAlphaMask(drawn, image.width, image.height, attributes, image.scale, values::color_of(image.mask), values::color_of(image.background));
                });
            },
            [&](magic_enum::enum_constant<rhino_frame_image_kind_objects_alpha>) {
                return masked([&](const CDisplayPipelineAttributes& attributes) {
                    return pipeline.GetObjectsAlphaMask(drawn, image.width, image.height, attributes, values::color_of(image.mask), values::color_of(image.background));
                });
            },
            [&](magic_enum::enum_constant<rhino_frame_image_kind_wires>) {
                return masked(
                    [&](const CDisplayPipelineAttributes& attributes) { return pipeline.GetWiresMask(drawn, image.width, image.height, attributes, image.scale, values::color_of(image.background)); });
            },
            [&](magic_enum::enum_constant<rhino_frame_image_kind_specular>) {
                return masked([&](const CDisplayPipelineAttributes& attributes) { return pipeline.GetSpecularMask(drawn, image.width, image.height, attributes, image.ignores_transparency); });
            }
        })
        .and_then(values::pixels_of)
        .transform([&receiver](const rhino_pixels& block) { values::deliver(receiver, std::array{block}); });
}

// --- [SCOPES]

auto lights_of(const CRhinoDisplayEngine& engine) -> std::vector<ON_Light> {
    const int count = engine.LightCount();
    std::vector<ON_Light> lights;
    lights.reserve(static_cast<std::size_t>(count));
    lights.append_range(std::views::indices(count) | std::views::transform([&engine](int index) { return values::borrowed(engine.GetLight(index)); }) | std::views::join);
    return lights;
}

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
    return active ? values::unpooled_catch(values::outcome_of, std::move(action)) : std::expected<void, values::Rhino_error>{};
}

template <typename Value, std::invocable<const Value&> Action>
auto apply_when(const std::optional<Value>& held, Action action) noexcept -> std::expected<void, values::Rhino_error> {
    return held.transform([&](const Value& value) { return values::unpooled_catch(values::outcome_of, [&] { return std::invoke(action, value); }); })
        .value_or(std::expected<void, values::Rhino_error>{});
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
            apply_when(frame.projection,
                [&] {
                    pipeline.PopProjection();
                    return std::expected<void, values::Rhino_error>{};
                }),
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
                    return values::unpooled_catch(values::outcome_of, [&] {
                        return values::require(!saves_depth || pipeline.CanSaveDepthBuffer(), values::Rhino_error::unsupported)
                            .and_then([&] {
                                frame->back_buffer = saves_back && pipeline.SaveBackBuffer();
                                return values::require(frame->back_buffer == saves_back, values::Rhino_error::unsupported);
                            })
                            .and_then([&] {
                                frame->depth = saves_depth && pipeline.SaveDepthBuffer();
                                return values::require(frame->depth == saves_depth, values::Rhino_error::unsupported);
                            })
                            .transform([&] {
                                std::ranges::for_each(projection, [&](const ON_Viewport& viewport) {
                                    pipeline.PushProjection(viewport);
                                    frame->projection = true;
                                });
                                std::ranges::for_each(replacement, [&](const auto& held) {
                                    frame->lights = lights_of(engine);
                                    replace_lights(engine, held);
                                });
                            })
                            .and_then([&] {
                                return values::borrowed(change.clipping)
                                    .transform([&](bool enabled) {
                                        frame->clipping = engine.UseClipPlanes();
                                        return set_clipping(pipeline, engine, enabled);
                                    })
                                    .value_or(std::expected<void, values::Rhino_error>{});
                            })
                            .transform([&] {
                                constexpr auto skip = [] static noexcept {};
                                const auto disable_color = [&] {
                                    engine.PushColorWriting(false);
                                    frame->color_write = true;
                                };
                                const auto clear_depth = [&] { engine.ClearDepthBuffer(); };
                                set(rhino_frame_push_flags_disables_color_write) ? disable_color() : skip();
                                (saves_depth || clears_in_place) ? clear_depth() : skip();
                            });
                    }).or_else([&](values::Rhino_error reason) {
                          return restore(*frame).and_then([reason] -> std::expected<void, values::Rhino_error> { return std::unexpected{reason}; });
                      }).transform([&frame] { return std::move(frame); });
                },
                values::present(pipeline.Engine(), values::Rhino_error::declined),
                values::decode_optional(lights, values::light_list_of));
        });
}

auto draw_nested(CRhinoDisplayPipeline& pipeline, std::optional<const rhino_uuid&> mode, CSupportChannels channels, int level, bool active) -> std::expected<void, values::Rhino_error> {
    const auto drawn = [&](CDisplayPipelineAttributes& used) {
        return values::require(pipeline.DrawNestedFrame(&used, pipeline.m_pChannelAttrs, channels, level, active), values::Rhino_error::declined);
    };
    return mode ? values::display_attributes_of(*mode).and_then([&drawn](const CDisplayPipelineAttributes& found) {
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
        [tolerance](CRhinoDisplayPipeline& target) { return values::positive(tolerance).transform([&target](double checked) { return frame_of(target, checked); }); },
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
