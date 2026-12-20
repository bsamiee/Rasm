#include "rhino/viewport/frames.h"

#import <Metal/MTLPixelFormat.h>
#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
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
#include "rhino/viewport/captures.hpp"

// --- [MODELS] --------------------------------------------------------------------------

struct rhino_prior_frame {
    static inline thread_local rhino_prior_frame* current{};
    CRhinoDisplayPipeline* pipeline;
    rhino::viewport::Frame_pass pass{*pipeline};
    rhino_prior_frame* outer{};
    std::vector<std::function<std::expected<void, rhino::values::Rhino_error>()>> actions{};

    auto remember(auto reverse) -> void {
        actions.emplace_back([undo = std::move(reverse)] { return rhino::values::build_from(std::cref(undo)); });
    }

    auto acquire(auto operation, auto reverse) -> std::expected<void, rhino::values::Rhino_error> {
        remember(std::move(reverse));
        auto unclaimed = boost::scope::make_scope_exit([this] noexcept { actions.pop_back(); });
        return rhino::values::build_from(std::move(operation)).transform([&] { unclaimed.set_active(false); });
    }

    auto restore() noexcept -> std::expected<void, rhino::values::Rhino_error> {
        return std::ranges::fold_left(actions | std::views::reverse, rhino::values::all(), [](auto first, auto& undo) static {
            const auto result = rhino::values::unpooled_catch(rhino::values::outcome_of, undo);
            return first ? result : first;
        });
    }
};

namespace rhino::viewport {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [IMAGES]

auto drawable(ON_2iSize size) -> bool {
    constexpr auto max_pixels = std::numeric_limits<DWORD>::max() / sizeof(std::uint32_t);
    return size.cx > 0 && size.cy > 0 && static_cast<std::uint64_t>(size.cx) * static_cast<std::uint64_t>(size.cy) <= max_pixels;
}

auto deliver_image(CRhinoDib& image, const rhino_rows& receiver, std::optional<ON_2iSize> size) -> std::expected<void, values::Rhino_error> {
    return values::read_dib_pixels(image, [&](const rhino_pixels& block) {
        return values::require(!size || (block.region.width == size->cx && block.region.height == size->cy), values::Rhino_error::mismatched).transform([&] {
            values::deliver(receiver, std::views::single(block));
        });
    });
}

auto draw_mask(CRhinoDisplayPipeline& pipeline, CRhinoDib& drawn, const CDisplayPipelineAttributes& attributes, ON_2iSize size, const rhino_frame_mask& request)
    -> std::expected<void, values::Rhino_error> {
    const bool wires = request.kind == rhino_frame_image_kind_wires_alpha || request.kind == rhino_frame_image_kind_wires;
    return values::require(drawable(size) && (!wires || request.scale > 0), values::Rhino_error::out_of_range).and_then([&] {
        const auto mask = values::color_of(request.mask);
        const auto background = values::color_of(request.background);
        const auto rendered = [](bool ok) static { return values::require(ok, values::Rhino_error::declined); };
        return values::visit_enumerator(request.kind,
            values::Overloaded{
                [&](magic_enum::enum_constant<rhino_frame_image_kind_wires_alpha>) {
                    return rendered(pipeline.GetWiresAlphaMask(drawn, size.cx, size.cy, attributes, request.scale, mask, background));
                },
                [&](magic_enum::enum_constant<rhino_frame_image_kind_objects_alpha>) { return rendered(pipeline.GetObjectsAlphaMask(drawn, size.cx, size.cy, attributes, mask, background)); },
                [&](magic_enum::enum_constant<rhino_frame_image_kind_wires>) { return rendered(pipeline.GetWiresMask(drawn, size.cx, size.cy, attributes, request.scale, background)); },
                [&](magic_enum::enum_constant<rhino_frame_image_kind_specular>) { return rendered(pipeline.GetSpecularMask(drawn, size.cx, size.cy, attributes, request.ignores_transparency)); },
                [](values::One_of<magic_enum::enum_constant<rhino_frame_image_kind_depth>, magic_enum::enum_constant<rhino_frame_image_kind_selection>> auto) static
                    -> std::expected<void, values::Rhino_error> { return std::unexpected{values::Rhino_error::unsupported}; }
            });
    });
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
    const auto attached = [encoder](MTLPixelFormat format, bool active = true) { return static_cast<std::uint32_t>(encoder != nullptr && active ? format : MTLPixelFormatInvalid); };
    return {
        .thickness_scale = thickness.value_or(0.0),
        .print_info = CRhinoPrintInfo::GetActiveDrawPrintInfo(),
        .device = (__bridge void*)pipeline.GetMetalDevice(),
        .command_queue = (__bridge void*)pipeline.GetMetalCommandQueue(),
        .render_encoder = encoder,
        .color_pixel_formats = {attached(color), attached(MTLPixelFormatR8Unorm, technical)},
        .depth_pixel_format = attached(MTLPixelFormatDepth32Float_Stencil8),
        .stencil_pixel_format = attached(MTLPixelFormatDepth32Float_Stencil8, !resolved),
        .raster_sample_count = encoder == nullptr ? 0U
                               : resolved         ? 1U
                                                  : static_cast<std::uint32_t>(RhinoApp().AppSettings().DisplaySettings().m_MsaaSampleCount),
        .serial = CRhinoDisplayPipeline::DrawFrameBufferSerialNumber(),
        .stereo_eye = static_cast<std::uint32_t>(pipeline.ActiveStereoProjection()),
        .frames_per_second = pipeline.GetFramesPerSecond(),
        .flags = values::held_flags(std::array{
            values::Row{.encoded = rhino_frame_flags_thick_display_active, .decoded = thickness.has_value()},
            values::Row{.encoded = rhino_frame_flags_display_precision_error_greater, .decoded = pipeline.IsDisplayPrecisionErrorGreaterThan(tolerance)},
            values::Row{.encoded = rhino_frame_flags_requires_complete_draw, .decoded = pipeline.RequiresCompleteDraw()},
            values::Row{.encoded = rhino_frame_flags_auxiliary_pass, .decoded = auxiliary},
            values::Row{.encoded = rhino_frame_flags_overlay_redraw, .decoded = !auxiliary && overlay}
        }),
        .reserved = 0U
    };
}

// --- [IMAGES]

auto mode_attributes(const rhino_uuid& mode) {
    return values::require_main_thread().and_then([&mode] { return values::display_attributes_of(mode); });
}

auto read_image(CRhinoDisplayPipeline& pipeline, const rhino_frame_image& image, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    CRhinoDib drawn;
    return values::visit_enumerator(image.kind,
        values::Overloaded{
            [&](magic_enum::enum_constant<rhino_frame_image_kind_depth>) {
                return values::require(pipeline.CopyDepthBufferTo(drawn, true, image.inverts_depth), values::Rhino_error::declined).and_then([&] { return deliver_image(drawn, receiver); });
            },
            [&](magic_enum::enum_constant<rhino_frame_image_kind_selection>) {
                return values::require(!pipeline.GeneratingSelectionMap(), values::Rhino_error::declined)
                    .and_then([&] { return values::present(pipeline.GetSelectionMap(), values::Rhino_error::declined); })
                    .and_then([&](CRhinoDib& map) { return deliver_image(map, receiver); });
            },
            [&](auto mask) {
                const ON_2iSize size{image.width, image.height};
                return (image.mode == nullptr ? values::present(pipeline.DisplayAttrs(), values::Rhino_error::declined) : mode_attributes(*image.mode))
                    .and_then([&](const CDisplayPipelineAttributes& attributes) {
                        return draw_mask(pipeline,
                            drawn,
                            attributes,
                            size,
                            rhino_frame_mask{
                                .kind = mask, .scale = image.scale, .mask = image.mask, .background = image.background, .ignores_transparency = image.ignores_transparency, .reserved = {}
                            });
                    })
                    .and_then([&] { return deliver_image(drawn, receiver, size); });
            }
        });
}

// --- [SCOPES]

auto replace_lights(CRhinoDisplayEngine& engine, const std::ranges::sized_range auto& lights) -> std::expected<void, values::Rhino_error> {
    engine.ClearLights();
    std::ranges::for_each(lights, [&engine](const ON_Light& light) { engine.AddLight(light); });
    return values::require(std::cmp_equal(engine.LightCount(), std::ranges::size(lights)), values::Rhino_error::unsupported);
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

auto push_frame(CRhinoDisplayPipeline& pipeline, const rhino_frame_projection& change) -> std::expected<std::unique_ptr<rhino_prior_frame>, values::Rhino_error> {
    const auto projection = values::borrowed(static_cast<const ON_Viewport*>(change.projection));
    const auto lights = values::borrowed(static_cast<const ON_SimpleArray<ON_Geometry*>*>(change.lights));
    const auto set = [&change](rhino_frame_push_flags flag) { return magic_enum::enum_flags_test(change.flags, flag); };
    const bool saves_back = set(rhino_frame_push_flags_saves_back_buffer);
    const bool saves_depth = set(rhino_frame_push_flags_clears_depth);
    const bool clears_in_place = set(rhino_frame_push_flags_clears_depth_in_place);
    return values::build_from(
        [&](CRhinoDisplayEngine& engine, const auto& replacement) {
            auto frame = std::make_unique<rhino_prior_frame>(&pipeline);
            const auto save = [&](bool requested, auto acquire, auto restore) {
                return apply_when(requested, [&] {
                    return frame->acquire([&] { return values::require(std::invoke(acquire, pipeline), values::Rhino_error::unsupported); },
                        [&pipeline, restore] { return values::require(std::invoke(restore, pipeline), values::Rhino_error::declined); });
                });
            };
            return apply_when(set(rhino_frame_push_flags_saves_attributes),
                [&] {
                    return values::present(pipeline.DisplayAttrs(), values::Rhino_error::declined).transform([&](const CDisplayPipelineAttributes& attributes) {
                        frame->remember([&pipeline, saved = std::make_shared<const CDisplayPipelineAttributes>(attributes)] {
                            return values::present(pipeline.m_pDisplayAttrs, values::Rhino_error::declined).transform([&](CDisplayPipelineAttributes& target) { target = *saved; });
                        });
                    });
                })
                .and_then([&] { return save(saves_back, &CRhinoDisplayPipeline::SaveBackBuffer, &CRhinoDisplayPipeline::RestoreBackBuffer); })
                .and_then([&] { return save(saves_depth, &CRhinoDisplayPipeline::SaveDepthBuffer, &CRhinoDisplayPipeline::RestoreDepthBuffer); })
                .and_then([&] {
                    return apply_when(projection, [&](const ON_Viewport& viewport) { return frame->acquire([&] { pipeline.PushProjection(viewport); }, [&pipeline] { pipeline.PopProjection(); }); });
                })
                .and_then([&] {
                    return apply_when(replacement, [&](const auto& held) {
                        const int limit = engine.MaxLightsSupported();
                        const auto prior = [&engine](int index) {
                            return values::present(engine.GetLight(index), values::Rhino_error::missing).transform([](const ON_Light& light) static { return light; });
                        };
                        return values::require(limit <= 0 || std::cmp_less_equal(held.size(), limit), values::Rhino_error::unsupported)
                            .and_then([&] { return values::traverse(std::views::indices(engine.LightCount()), prior); })
                            .and_then([&](std::vector<ON_Light> original) {
                                frame->remember([&engine, saved = std::move(original)] { return replace_lights(engine, saved); });
                                return replace_lights(engine, held);
                            });
                    });
                })
                .and_then([&] {
                    return apply_when(values::borrowed(change.clipping), [&](bool enabled) {
                        frame->remember([&pipeline, &engine, prior = engine.UseClipPlanes()] { return set_clipping(pipeline, engine, prior); });
                        return set_clipping(pipeline, engine, enabled);
                    });
                })
                .and_then([&] {
                    return apply_when(
                        set(rhino_frame_push_flags_disables_color_write), [&] { return frame->acquire([&engine] { engine.PushColorWriting(false); }, [&engine] { engine.PopColorWriting(); }); });
                })
                .and_then([&] { return apply_when(saves_depth || clears_in_place, [&] { engine.ClearDepthBuffer(); }); })
                .or_else([&](values::Rhino_error reason) { return frame->restore().and_then([reason] -> std::expected<void, values::Rhino_error> { return std::unexpected{reason}; }); })
                .transform([&frame] {
                    frame->outer = std::exchange(rhino_prior_frame::current, frame.get());
                    return std::move(frame);
                });
        },
        values::all(values::flag_set_of(change.flags), values::require(!saves_depth || !clears_in_place, values::Rhino_error::invalid))
            .and_then([&] { return values::require(!saves_depth || pipeline.CanSaveDepthBuffer(), values::Rhino_error::unsupported); })
            .and_then([&] { return values::present(pipeline.Engine(), values::Rhino_error::declined); }),
        values::decode_optional(lights, values::light_list_of));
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
        const auto pop = [&] {
            return values::require(prior == rhino_prior_frame::current && prior->pipeline == pipeline, values::Rhino_error::mismatched).and_then([&] {
                const std::unique_ptr<rhino_prior_frame> owned{prior};
                rhino_prior_frame::current = owned->outer;
                const auto* const live = CRhinoDisplayPipeline::FromRuntimeSerialNumber(owned->pass.serial);
                return values::require(live == owned->pipeline && owned->pass == Frame_pass{*owned->pipeline}, values::Rhino_error::mismatched).and_then([&] { return owned->restore(); });
            });
        };
        return prior == nullptr ? values::all() : pop();
    });
}

}
