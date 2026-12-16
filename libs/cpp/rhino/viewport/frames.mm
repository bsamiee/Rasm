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

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"
#include "rhino/viewport/frames.hpp"

// --- [MODELS] --------------------------------------------------------------------------

struct rasm_rhino_prior_frame {
    std::reference_wrapper<CRhinoDisplayPipeline> pipeline;
    std::optional<CDisplayPipelineAttributes> attributes;
    rhino::viewport::Pushed pushed;
};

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
        .frames_per_second = pipeline.GetFramesPerSecond(),
        .flags = (thickness ? rasm_rhino_frame_flags_thick_display_active : rasm_rhino_frame_flags_none)
                 | (pipeline.IsDisplayPrecisionErrorGreaterThan(tolerance) ? rasm_rhino_frame_flags_display_precision_error_greater : rasm_rhino_frame_flags_none)
                 | (pipeline.RequiresCompleteDraw() ? rasm_rhino_frame_flags_requires_complete_draw : rasm_rhino_frame_flags_none)
                 | frame,
        .reserved = 0U
    };
}

// --- [IMAGES]

auto read_image(CRhinoDisplayPipeline& pipeline, const rasm_rhino_frame_image& image, const rasm_rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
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

template <std::invocable Action>
auto apply_when(bool active, Action action) noexcept -> std::expected<void, values::Rhino_error> {
    return active ? values::unpooled_catch(values::outcome_of, std::move(action)) : std::expected<void, values::Rhino_error>{};
}

auto push_frame(CRhinoDisplayPipeline& target, std::optional<const ON_Viewport&> projection, std::optional<const ON_SimpleArray<ON_Geometry*>&> lights, rasm_rhino_frame_push_flags flags)
    -> std::expected<std::unique_ptr<rasm_rhino_prior_frame>, values::Rhino_error> {
    const auto attributes = values::borrowed(target.DisplayAttrs());
    return values::build_from(
        [&target, projection, attributes](rasm_rhino_frame_push_flags held,
            const std::optional<std::vector<std::reference_wrapper<const ON_Light>>>& listed) -> std::expected<std::unique_ptr<rasm_rhino_prior_frame>, values::Rhino_error> {
            const auto set = [held](rasm_rhino_frame_push_flags flag) { return magic_enum::enum_flags_test(held, flag); };
            const bool saves = set(rasm_rhino_frame_push_flags_saves_attributes);
            const bool clears = set(rasm_rhino_frame_push_flags_clears_depth);
            const bool discards = set(rasm_rhino_frame_push_flags_clears_depth_in_place);
            return values::require(!clears || !discards, values::Rhino_error::invalid).and_then([&] { return values::require(!saves || attributes, values::Rhino_error::declined); }).and_then([&] {
                auto owned = std::make_unique<rasm_rhino_prior_frame>(target, saves ? std::optional{*attributes} : std::nullopt, Pushed{});
                return push(target,
                    {.projection = projection,
                        .lights = listed.transform([](const auto& list) static { return std::span{list}; }),
                        .depth = clears     ? Depth_buffer::clear_and_restore
                                 : discards ? Depth_buffer::clear_in_place
                                            : Depth_buffer::unchanged,
                        .saves_back_buffer = set(rasm_rhino_frame_push_flags_saves_back_buffer),
                        .writes_color = set(rasm_rhino_frame_push_flags_disables_color_write) ? std::optional{false} : std::nullopt})
                    .transform([&owned](Pushed pushed) noexcept {
                        owned->pushed = std::move(pushed);
                        return std::move(owned);
                    });
            });
        },
        values::flag_set_of(flags),
        values::decode_optional(lights, light_list_of));
}

auto pop_frame(std::unique_ptr<rasm_rhino_prior_frame> frame) noexcept -> std::expected<void, values::Rhino_error> {
    CRhinoDisplayPipeline& pipeline = frame->pipeline.get();
    const auto attributes = apply_when(frame->attributes.has_value(),
        [&] { return values::present(pipeline.m_pDisplayAttrs, values::Rhino_error::declined).transform([&](CDisplayPipelineAttributes& target) { target = *frame->attributes; }); });
    const auto state = restore(pipeline, frame->pushed);
    return attributes ? state : attributes;
}

auto draw_nested(CRhinoDisplayPipeline& pipeline, std::optional<const rasm_rhino_uuid&> mode, CSupportChannels channels, int level, bool active) -> std::expected<void, values::Rhino_error> {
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

auto source_of(const CRhinoViewport& viewport) -> const CRhinoViewport& {
    ON_SimpleArray<unsigned int> serials;
    const auto count = viewport.DocumentRuntimeSerialNumber() == CRhinoDoc::NullRuntimeSerialNumber ? CRhinoViewport::GetViewportList(CRhinoDoc::NullRuntimeSerialNumber, 0U, serials) : 0U;
    auto copied = serials
                  | std::views::take(count)
                  | std::views::transform([](unsigned int serial) { return values::borrowed(CRhinoViewport::FromRuntimeSerialNumber(serial)); })
                  | std::views::join
                  | std::views::filter([&viewport](const CRhinoViewport& held) {
                        return held.DocumentRuntimeSerialNumber() != CRhinoDoc::NullRuntimeSerialNumber && held.ViewportId() == viewport.ViewportId();
                    });
    const auto source = copied.begin();
    return source == copied.end() ? viewport : *source;
}

auto light_list_of(const ON_SimpleArray<ON_Geometry*>& geometry) -> std::expected<std::vector<std::reference_wrapper<const ON_Light>>, values::Rhino_error> {
    return values::traverse(geometry, [](const ON_Geometry* element) static { return values::as<ON_Light>(element); });
}

auto push(CRhinoDisplayPipeline& pipeline, const Frame_change& change) -> std::expected<Pushed, values::Rhino_error> {
    const bool saves_depth = change.depth == Depth_buffer::clear_and_restore;
    return values::present(pipeline.Engine(), values::Rhino_error::declined).and_then([&](CRhinoDisplayEngine& engine) {
        Pushed pushed{};
        return values::unpooled_catch(values::outcome_of, [&] {
            return values::require(!saves_depth || pipeline.CanSaveDepthBuffer(), values::Rhino_error::unsupported)
                .and_then([&] {
                    pushed.back_buffer = change.saves_back_buffer && pipeline.SaveBackBuffer();
                    return values::require(pushed.back_buffer == change.saves_back_buffer, values::Rhino_error::unsupported);
                })
                .and_then([&] {
                    pushed.depth = saves_depth && pipeline.SaveDepthBuffer();
                    return values::require(pushed.depth == saves_depth, values::Rhino_error::unsupported);
                })
                .and_then([&] {
                    std::ranges::for_each(change.projection, [&](const ON_Viewport& viewport) {
                        pipeline.PushProjection(viewport);
                        pushed.projection = true;
                    });
                    std::ranges::for_each(change.lights, [&](auto lights) {
                        pushed.lights = lights_of(engine);
                        replace_lights(engine, lights);
                    });
                    std::ranges::for_each(change.writes_color, [&](bool writes) {
                        engine.PushColorWriting(writes);
                        pushed.color_write = true;
                    });
                    return apply_when(change.depth != Depth_buffer::unchanged, [&] { return std::expected<void, values::Rhino_error>{}.transform([&] { engine.ClearDepthBuffer(); }); });
                });
        }).or_else([&](values::Rhino_error reason) {
              return restore(pipeline, pushed).and_then([reason] -> std::expected<void, values::Rhino_error> { return std::unexpected{reason}; });
          }).transform([&pushed] { return std::move(pushed); });
    });
}

auto restore(CRhinoDisplayPipeline& pipeline, const Pushed& pushed) noexcept -> std::expected<void, values::Rhino_error> {
    const auto engine = values::present(pipeline.Engine(), values::Rhino_error::declined);
    return values::each(
        std::array{
            apply_when(pushed.color_write, [&] { return engine.transform([](CRhinoDisplayEngine& held) static { held.PopColorWriting(); }); }),
            apply_when(pushed.lights.has_value(), [&] { return engine.transform([&](CRhinoDisplayEngine& held) { replace_lights(held, *pushed.lights); }); }),
            apply_when(pushed.projection, [&] { return std::expected<void, values::Rhino_error>{}.transform([&] { pipeline.PopProjection(); }); }),
            apply_when(pushed.depth, [&] { return values::require(pipeline.RestoreDepthBuffer(), values::Rhino_error::declined); }),
            apply_when(pushed.back_buffer, [&] { return values::require(pipeline.RestoreBackBuffer(), values::Rhino_error::declined); })
        },
        std::identity{});
}

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [READS]

extern "C" rasm_rhino_status rasm_rhino_frame_read(void* pipeline, double tolerance, rasm_rhino_frame* frame) noexcept {
    return values::boundary(
        values::borrowed(frame),
        [tolerance](CRhinoDisplayPipeline& target) { return values::positive(tolerance).transform([&target](double checked) { return frame_of(target, checked); }); },
        values::borrowed(static_cast<CRhinoDisplayPipeline*>(pipeline)));
}

extern "C" rasm_rhino_status rasm_rhino_frame_image_read(void* pipeline, const rasm_rhino_frame_image* image, rasm_rhino_rows pixels) noexcept {
    return values::boundary([&pixels](CRhinoDisplayPipeline& target, const rasm_rhino_frame_image& stated) { return read_image(target, stated, pixels); },
        values::borrowed(static_cast<CRhinoDisplayPipeline*>(pipeline)),
        values::borrowed(image));
}

// --- [SCOPES]

extern "C" rasm_rhino_status rasm_rhino_frame_push(void* pipeline, const rasm_rhino_frame_scope* scope, rasm_rhino_prior_frame* _Nullable* _Nonnull prior) noexcept {
    return values::boundary(
        values::borrowed(prior),
        [](CRhinoDisplayPipeline& target, const rasm_rhino_frame_scope& stated) {
            const auto no_prior = [] static { return std::unique_ptr<rasm_rhino_prior_frame>{}; };
            return values::visit_enumerator(stated.kind,
                values::Overloaded{
                    [&](magic_enum::enum_constant<rasm_rhino_frame_scope_kind_projection>) {
                        return push_frame(target,
                            values::borrowed(static_cast<const ON_Viewport*>(stated.data.projection.projection)),
                            values::borrowed(static_cast<const ON_SimpleArray<ON_Geometry*>*>(stated.data.projection.lights)),
                            stated.data.projection.flags);
                    },
                    [&](magic_enum::enum_constant<rasm_rhino_frame_scope_kind_nested>) {
                        return draw_nested(target, values::borrowed(stated.data.nested.mode), CSupportChannels{stated.data.nested.channels}, stated.data.nested.level, stated.data.nested.active)
                            .transform(no_prior);
                    },
                    [&](magic_enum::enum_constant<rasm_rhino_frame_scope_kind_captured>) {
                        return values::as<ON_Viewport>(stated.data.captured).and_then([&target](const ON_Viewport& destination) { return draw_captured(target, destination); }).transform(no_prior);
                    }
                });
        },
        values::borrowed(static_cast<CRhinoDisplayPipeline*>(pipeline)),
        values::borrowed(scope));
}

extern "C" rasm_rhino_status rasm_rhino_frame_pop(void* pipeline, rasm_rhino_prior_frame* _Nullable prior) noexcept {
    return values::boundary([pipeline, prior] {
        return values::borrowed(prior)
            .transform([pipeline](rasm_rhino_prior_frame& saved) {
                return values::require(&saved.pipeline.get() == pipeline, values::Rhino_error::mismatched).and_then([&saved] { return pop_frame(std::unique_ptr<rasm_rhino_prior_frame>{&saved}); });
            })
            .value_or(std::expected<void, values::Rhino_error>{});
    });
}

}
