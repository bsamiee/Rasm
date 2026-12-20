#include "rhino/render/windows.h"

#include <RhRdkPlugIn.h>
#include <boost/scope/unique_resource.hpp>
#include <magic_enum/magic_enum.hpp>

#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <ranges>
#include <span>
#include <utility>

#include "rhino/render/holds.hpp"
#include "rhino/render/windows.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/buffers.h"
#include "rhino/values/callbacks.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"
#include "rhino/values/pixels.h"

namespace rhino::render {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

static_assert(std::to_underlying(rhino_render_stage_flags_early) == IRhRdkPostEffectPipeline::CreationFlags_DisableEarlyPostEffects);
static_assert(std::to_underlying(rhino_render_stage_flags_tone_mapping) == IRhRdkPostEffectPipeline::CreationFlags_DisableToneMappingPostEffects);
static_assert(std::to_underlying(rhino_render_stage_flags_late) == IRhRdkPostEffectPipeline::CreationFlags_DisableLatePostEffects);
static_assert(std::to_underlying(rhino_render_stage_flags_gamma) == IRhRdkPostEffectPipeline::CreationFlags_DisableGamma);

static_assert(matching_flags<rhino_effect_histogram_flags, IRhRdkPostEffectPipeline::Histograms>);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WINDOWS]

auto window_of(rhino_uuid session) -> std::expected<std::reference_wrapper<IRhRdkRenderWindow>, values::Rhino_error> {
    return require_rdk(values::Rhino_error::missing).and_then([session] { return values::present(RhRdkFindRenderWindow(std::bit_cast<ON_UUID>(session)), values::Rhino_error::missing); });
}

// --- [FILES]

template <auto Write>
auto write_file(rhino_uuid session, const rhino_text& filename, const auto&... settings) -> std::expected<rhino_render_file_result, values::Rhino_error> {
    return values::terminated_text(filename).and_then([&](const ON_wString& path) {
        return values::require(!path.IsEmpty(), values::Rhino_error::invalid).and_then([session] { return window_of(session); }).and_then([&](const IRhRdkRenderWindow& window) {
            return encoded<rhino_render_file_result>(std::invoke(Write, window, path.Array(), settings...));
        });
    });
}

// --- [CHANNELS]

auto pixel_order(const ON_UUID& channel) -> ComponentOrder {
    const auto among = [&channel](const auto&... ids) { return ((channel == ids) || ...); };
    return among(IRhRdkRenderWindow::chanRGBA,
               IRhRdkRenderWindow::chanWireframeRGBA,
               IRhRdkRenderWindow::chanWireframePointsRGBA,
               IRhRdkRenderWindow::chanWireframeIsocurvesRGBA,
               IRhRdkRenderWindow::chanWireframeCurvesRGBA,
               IRhRdkRenderWindow::chanWireframeAnnotationsRGBA)
               ? ComponentOrder::RGBA
           : among(IRhRdkRenderWindow::chanRGB, IRhRdkRenderWindow::chanAlbedoRGB, IRhRdkRenderWindow::chanNormalXYZ) ? ComponentOrder::RGB
                                                                                                                      : ComponentOrder::Irrelevant;
}

auto layout(const rhino_pixels& block, ON_2iSize extent, unsigned int pixel_size) -> std::expected<int, values::Rhino_error> {
    return values::all(
        values::require(block.pixel_size == pixel_size && pixel_size != 0U, values::Rhino_error::mismatched), values::require(fits(block.region, extent), values::Rhino_error::out_of_range))
        .and_then([&] {
            const auto row = static_cast<std::size_t>(block.region.width) * pixel_size;
            const auto stride = block.stride == 0UZ ? row : block.stride;
            return values::require(stride >= row && block.length >= row && static_cast<std::size_t>(block.region.height - 1) <= (block.length - row) / stride, values::Rhino_error::out_of_range)
                .and_then([stride] { return values::bounded_count<int>(stride); });
        });
}

auto transfer_pixels(values::One_of<IRhRdkRenderWindow::IChannelEx> auto& channel, const rhino_pixels& block, std::span<std::uint8_t> pixels) -> std::expected<void, values::Rhino_error> {
    return layout(block, {channel.Width(), channel.Height()}, channel.PixelSize()).and_then([&](int stride) {
        const auto order = pixel_order(channel.Id());
        const auto exchange = values::Overloaded{
            [](const IRhRdkRenderWindow::IChannelEx& source, auto... destination) static { return source.GetValueRect(destination...); },
            [](IRhRdkRenderWindow::IChannelEx& target, auto... source) static { return target.SetValueRect(source...); }
        };
        const auto [x, y, width, height] = block.region;
        const auto transfer = [&](int top, int rows, int offset) {
            const auto data = pixels.subspan(static_cast<std::size_t>(offset) * static_cast<std::size_t>(stride));
            return values::require(exchange(channel, x, top, width, rows, stride, order, data.data()), values::Rhino_error::declined);
        };
        return block.bottom_up ? values::each(std::views::indices(height), [&](int row) { return transfer(y + row, 1, height - row - 1); }) : transfer(y, height, 0);
    });
}

auto use_channel(IRhRdkRenderWindow& window, const ON_UUID& id, auto operate) -> std::expected<void, values::Rhino_error> {
    const auto held =
        std::unique_ptr<IRhRdkRenderWindow::IChannel, decltype([](IRhRdkRenderWindow::IChannel* opened) static noexcept { values::contain([opened] { opened->Close(); }); })>{window.OpenChannel(id)};
    return values::present(dynamic_cast<IRhRdkRenderWindow::IChannelEx*>(held.get()), values::Rhino_error::missing).and_then(std::move(operate));
}

template <values::One_of<IRhRdkRenderWindow::IChannelEx> Channel>
auto transfer_channel(const rhino_channel_source& from, const rhino_pixels& block) -> std::expected<void, values::Rhino_error> {
    return values::elements_of(static_cast<std::uint8_t*>(block.data), block.length).and_then([&](std::span<std::uint8_t> pixels) {
        const auto transfer = [&](Channel& channel) { return transfer_pixels(channel, block, pixels); };
        return values::visit_enumerator(from.kind,
            values::Overloaded{
                [&](magic_enum::enum_constant<rhino_channel_source_kind_window>) {
                    return window_of(from.session).and_then([&](IRhRdkRenderWindow& window) { return use_channel(window, std::bit_cast<ON_UUID>(from.channel), transfer); });
                },
                [&](magic_enum::enum_constant<rhino_channel_source_kind_channel>) {
                    return values::present(
                        dynamic_cast<Channel*>(static_cast<IRhRdkRenderWindow::IChannel*>(from.source)), from.source == nullptr ? values::Rhino_error::invalid : values::Rhino_error::mismatched)
                        .and_then(transfer);
                },
                [&](magic_enum::enum_constant<rhino_channel_source_kind_effect>) {
                    return values::present(static_cast<IRhRdkPostEffectPipeline::IChannel*>(from.source), values::Rhino_error::invalid)
                        .and_then([](IRhRdkPostEffectPipeline::IChannel& held) static { return values::present(std::forward_like<Channel&>(held).CPU(), values::Rhino_error::unsupported); })
                        .and_then(transfer);
                }
            });
    });
}

// --- [EFFECTS]

auto run_effects(IRhRdkRenderWindow& window, const rhino_effect_run& spec, const rhino_pixels& output) -> std::expected<void, values::Rhino_error> {
    return values::build_from(
        [&](IRhRdkPostEffectPipeline::ExecuteContexts context, std::span<std::uint8_t> pixels) {
            constexpr int all = IRhRdkPostEffectPipeline::CreationFlags_DisableAllPostEffects | IRhRdkPostEffectPipeline::CreationFlags_DisableGamma;
            const auto showing = std::bit_cast<ON_UUID>(spec.showing_channel);
            const auto result = std::bit_cast<ON_UUID>(spec.output_channel);
            const auto [left, top, width, height] = output.region;
            const auto region = ON_4iRect{left, top, left + width, top + height};
            const auto histograms = static_cast<IRhRdkPostEffectPipeline::Histograms>(spec.histograms);
            const std::unique_ptr<IRhRdkPostEffectPipeline> pipeline{IRhRdkPostEffectPipeline::New(window, showing, all ^ static_cast<int>(spec.stages))};
            return values::present(pipeline.get(), values::Rhino_error::missing)
                .and_then([&](IRhRdkPostEffectPipeline& held) { return values::require(held.Execute(region, spec.rendering, context, histograms), values::Rhino_error::declined); })
                .and_then([&] { return values::present(pipeline->GetChannelForRead(result, 0U), values::Rhino_error::missing); })
                .and_then([](const IRhRdkPostEffectPipeline::IChannel& read) static { return values::present(read.CPU(), values::Rhino_error::unsupported); })
                .and_then([&](const IRhRdkRenderWindow::IChannelEx& read) { return transfer_pixels(read, output, pixels); });
        },
        values::all(values::flag_set_of(spec.stages), values::flag_set_of(spec.histograms), layout(output, window.Size(), output.pixel_size)).and_then([&] {
            return values::enumerator_of(static_cast<IRhRdkPostEffectPipeline::ExecuteContexts>(spec.context));
        }),
        values::elements_of(static_cast<std::uint8_t*>(output.data), output.length));
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SESSIONS]

auto open_session(const CRhinoDoc& document, const ON_UUID& engine, const ON_3dmView& camera, ON_2iSize size)
    -> std::expected<boost::scope::unique_resource<ON_UUID, Dispose_session>, values::Rhino_error> {
    return require_rdk(values::Rhino_error::declined)
        .and_then([&] { return values::present(RhRdkNewRenderSession(document, engine), values::Rhino_error::declined); })
        .and_then([&](IRhRdkRenderSession& opened) {
            boost::scope::unique_resource owned{opened.RenderSessionId(), Dispose_session{}};
            auto& window = opened.RenderWindow();
            window.SetView(camera);
            return values::require(window.SetSize(size), values::Rhino_error::declined).transform([&] { return std::move(owned); });
        });
}

// --- [VIEWS]

auto view_of(const rhino_render_view& given) -> std::expected<ON_3dmView, values::Rhino_error> {
    return values::build_from(
        [&](const ON_Viewport& viewport, ON_FocalBlurModes blur) {
            ON_3dmView view;
            view.m_vp = viewport;
            view.SetFocalBlurMode(blur);
            view.SetFocalBlurDistance(given.blur_distance);
            view.SetFocalBlurAperture(given.blur_aperture);
            view.SetFocalBlurJitter(given.blur_jitter);
            view.SetFocalBlurSampleCount(given.blur_samples);
            return view;
        },
        values::present(static_cast<const ON_Viewport*>(given.viewport), values::Rhino_error::invalid),
        values::enumerator_of(static_cast<ON_FocalBlurModes>(given.blur)));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [WINDOWS]

extern "C" rhino_status rhino_render_window_create(uint32_t document, const rhino_render_view* view, int32_t width, int32_t height, rhino_uuid* session) noexcept {
    return values::boundary(
        values::borrowed(session),
        [=](const rhino_render_view& given) {
            return values::all(values::require_main_thread(), values::require(width > 0 && height > 0, values::Rhino_error::out_of_range)).and_then([&] {
                return values::build_from(
                    [&](const CRhinoDoc& doc, const ON_3dmView& camera) {
                        return open_session(doc, ON_nil_uuid, camera, {width, height}).transform([](auto owned) static {
                            const auto id = owned.get();
                            owned.release();
                            return std::bit_cast<rhino_uuid>(id);
                        });
                    },
                    values::document_of(document),
                    view_of(given));
            });
        },
        values::borrowed(view));
}

extern "C" void rhino_render_window_destroy(rhino_uuid session) noexcept {
    const auto dispose = [session] { values::contain([&session] { return session_of(session).transform([](IRhRdkRenderSession& found) static { found.Dispose(); }); }); };
    values::contain([&] { values::on_main_thread() ? dispose() : values::post(dispose); });
}

extern "C" rhino_status rhino_render_window_view_read(rhino_uuid session, rhino_render_view* view) noexcept {
    return values::boundary(
        [session](rhino_render_view& target) { return window_of(session).and_then([&](const IRhRdkRenderWindow& window) { return read_camera(window.View(), target.viewport, target); }); },
        values::borrowed(view));
}

extern "C" rhino_status rhino_render_window_channel_add(rhino_uuid session, rhino_uuid channel, uint32_t pixel_size) noexcept {
    return values::boundary([=] {
        const auto id = std::bit_cast<ON_UUID>(channel);
        return values::require(pixel_size != 0U && !ON_UuidIsNil(id), values::Rhino_error::invalid).and_then([&] { return window_of(session); }).and_then([&](IRhRdkRenderWindow& target) {
            const auto placed =
                target.IsChannelAvailable(id)
                    ? use_channel(target, id, [&](const IRhRdkRenderWindow::IChannelEx& held) { return values::require(held.PixelSize() == pixel_size, values::Rhino_error::mismatched); })
                    : values::require(target.AddChannel(id, pixel_size), values::Rhino_error::declined);
            return placed.and_then([&] { return values::require(target.PreAllocateChannel(id), values::Rhino_error::declined); });
        });
    });
}

extern "C" rhino_status rhino_render_window_channel_show(rhino_uuid session, rhino_uuid channel) noexcept {
    return values::boundary([=] {
        return window_of(session).and_then([id = std::bit_cast<ON_UUID>(channel)](IRhRdkRenderWindow& target) { return values::require(target.ShowChannel(id), values::Rhino_error::declined); });
    });
}

extern "C" rhino_status rhino_render_window_channel_shown(rhino_uuid session, rhino_uuid* channel) noexcept {
    return values::boundary(
        values::borrowed(channel), [session] { return window_of(session).transform([](const IRhRdkRenderWindow& window) static { return std::bit_cast<rhino_uuid>(window.ShowingChannel()); }); });
}

extern "C" rhino_status rhino_render_window_finish(rhino_uuid session, rhino_render_outcome outcome) noexcept {
    return values::boundary([=] {
        return session_of(session).and_then([outcome](IRhRdkRenderSession& held) {
            using enum IRhRdkRenderWindow::RenderResult;
            const auto finish = [&held](IRhRdkRenderWindow::RenderResult status) -> std::expected<void, values::Rhino_error> {
                held.RenderWindow().EndAsyncRender(status);
                return {};
            };
            return values::visit_enumerator(outcome,
                values::Overloaded{
                    [&](magic_enum::enum_constant<rhino_render_outcome_completed>) { return finish(Completed); },
                    [&](magic_enum::enum_constant<rhino_render_outcome_canceled>) {
                        held.SetWasCanceled();
                        return finish(Completed);
                    },
                    [&](magic_enum::enum_constant<rhino_render_outcome_failed>) { return finish(Failed); }
                });
        });
    });
}

extern "C" rhino_status rhino_render_window_save(rhino_uuid session, rhino_text filename, rhino_uuid renderer, bool saves_alpha, rhino_render_file_result* result) noexcept {
    return values::boundary(values::borrowed(result), [&] { return write_file<&IRhRdkRenderWindow::SaveRenderImageAs>(session, filename, std::bit_cast<ON_UUID>(renderer), saves_alpha); });
}

extern "C" rhino_status rhino_render_frame_write(rhino_uuid session, rhino_text filename, rhino_render_file_result* result) noexcept {
    return values::boundary(values::borrowed(result), [&] { return write_file<&IRhRdkRenderWindow::WriteFrameBufferFile>(session, filename); });
}

// --- [CHANNELS]

extern "C" rhino_status rhino_channel_read(const rhino_channel_source* source, const rhino_pixels* pixels) noexcept {
    return values::boundary(transfer_channel<const IRhRdkRenderWindow::IChannelEx>, values::borrowed(source), values::borrowed(pixels));
}

extern "C" rhino_status rhino_channel_write(const rhino_channel_source* source, const rhino_pixels* pixels) noexcept {
    return values::boundary(transfer_channel<IRhRdkRenderWindow::IChannelEx>, values::borrowed(source), values::borrowed(pixels));
}

// --- [EFFECTS]

extern "C" rhino_status rhino_post_effect_parameter_write(void* collection, rhino_post_effect_stage stage, rhino_uuid id, rhino_text name, rhino_text_pair parameter, bool on, bool shown) noexcept {
    return values::boundary(
        [&](ON_PostEffects& effects) {
            return values::build_from(
                [&](ON_PostEffect::Types type, const ON_wString& key, const ON_wString& text) {
                    const auto identifier = std::bit_cast<ON_UUID>(id);
                    const ON_XMLVariant value{text.Array()};
                    const auto update = [&](ON_PostEffect& effect) {
                        const auto insert = [&] {
                            ON_PostEffectParams parameters;
                            return effect.GetAllParameters(parameters) && parameters.SetParam(key, value) && effect.SetAllParameters(parameters);
                        };
                        return values::require(effect.Type() == type, values::Rhino_error::mismatched).and_then([&] {
                            return values::require(effect.SetParameter(key, value) || insert(), values::Rhino_error::declined);
                        });
                    };
                    const auto create = [&] {
                        return values::terminated_text(name).and_then([&](const ON_wString& label) {
                            ON_PostEffectParams parameters;
                            const bool listable = type != ON_PostEffect::Types::ToneMapping;
                            return values::require(parameters.SetParam(key, value) && effects.AddPostEffect(type, identifier, label, parameters, listable, on, shown), values::Rhino_error::declined);
                        });
                    };
                    const auto effect = values::borrowed(effects.PostEffectFromId(identifier));
                    return effect ? update(*effect) : create();
                },
                values::enumerator_of(stage).transform([](rhino_post_effect_stage selected) static { return static_cast<ON_PostEffect::Types>(selected); }),
                values::terminated_text(parameter.key),
                values::terminated_text(parameter.value));
        },
        values::borrowed(static_cast<ON_PostEffects*>(collection)));
}

extern "C" rhino_status rhino_render_effects_run(rhino_uuid session, const rhino_effect_run* run, const rhino_pixels* pixels) noexcept {
    return values::boundary(
        [session](const rhino_effect_run& spec, const rhino_pixels& output) { return window_of(session).and_then([&](IRhRdkRenderWindow& window) { return run_effects(window, spec, output); }); },
        values::borrowed(run),
        values::borrowed(pixels));
}

extern "C" rhino_status rhino_post_effect_report(void* pipeline, int32_t rows, bool* proceed) noexcept {
    return values::boundary(
        values::borrowed(proceed),
        [rows](IRhRdkPostEffectPipeline& running) { return values::require(rows >= 0, values::Rhino_error::out_of_range).transform([&] { return running.ReportProgress(rows); }); },
        values::borrowed(static_cast<IRhRdkPostEffectPipeline*>(pipeline)));
}

}
