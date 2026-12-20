#include "rhino/render/windows.h"

#include <RhRdkPlugIn.h>
#include <boost/scope/unique_resource.hpp>
#include <stdckdint.h>

#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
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
            std::size_t prefix{};
            const auto prior_rows = static_cast<std::size_t>(block.region.height - 1);
            return values::require(stride >= row && row <= block.length && !ckd_mul(&prefix, prior_rows, stride) && prefix <= block.length - row, values::Rhino_error::out_of_range).and_then([stride] {
                return values::bounded_count<int>(stride);
            });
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
    return values::elements_of(static_cast<std::uint8_t*>(block.data), block.length).and_then([&](std::span<std::uint8_t> pixels) -> std::expected<void, values::Rhino_error> {
        const auto transfer = [&](Channel& channel) { return transfer_pixels(channel, block, pixels); };
        switch (from.kind) {
        case rhino_channel_source_kind_window:
            return window_of(from.session).and_then([&](IRhRdkRenderWindow& window) { return use_channel(window, std::bit_cast<ON_UUID>(from.channel), transfer); });
        case rhino_channel_source_kind_channel:
            return values::present(
                dynamic_cast<Channel*>(static_cast<IRhRdkRenderWindow::IChannel*>(from.source)), from.source == nullptr ? values::Rhino_error::invalid : values::Rhino_error::mismatched)
                .and_then(transfer);
        case rhino_channel_source_kind_effect:
            return values::present(static_cast<IRhRdkPostEffectPipeline::IChannel*>(from.source), values::Rhino_error::invalid)
                .and_then([](IRhRdkPostEffectPipeline::IChannel& held) static { return values::present(std::forward_like<Channel&>(held).CPU(), values::Rhino_error::unsupported); })
                .and_then(transfer);
        }
        return std::unexpected{values::Rhino_error::invalid};
    });
}

// --- [EFFECTS]

auto each_parameter(const ON_XMLParameters& parameters, auto use) -> std::expected<void, values::Rhino_error> {
    const ON_XMLParameters::CIterator entries{parameters};
    ON_wString name;
    ON_XMLVariant value;
    std::expected<void, values::Rhino_error> outcome;
    while (outcome && entries.Next(name, value)) {
        outcome = use(name, value);
    }
    return outcome;
}

auto restore_parameters(ON_PostEffect& current, const ON_PostEffect& prior, const ON_PostEffect& applied) -> std::expected<void, values::Rhino_error> {
    ON_PostEffectParams live;
    ON_PostEffectParams before;
    ON_PostEffectParams written;
    return values::require(current.GetAllParameters(live) && prior.GetAllParameters(before) && applied.GetAllParameters(written), values::Rhino_error::declined).and_then([&] {
        const auto& live_parameters = live.AsXMLParameters();
        const auto& prior_parameters = before.AsXMLParameters();
        const auto& applied_parameters = written.AsXMLParameters();
        const auto parameter = [](const ON_XMLParameters& parameters, const ON_wString& name) static -> std::optional<ON_XMLVariant> {
            ON_XMLVariant value;
            return parameters.GetParam(name.Array(), value) ? std::optional{value} : std::nullopt;
        };
        const auto equal = [](const std::optional<ON_XMLVariant>& left, const std::optional<ON_XMLVariant>& right) static {
            return left && right
                       ? left->Type() == right->Type() && left->Units() == right->Units()
                             && (left->Type() == ON_XMLVariant::Types::Buffer ? ON_Buffer::Compare(left->GetBuffer(), right->GetBuffer()) == 0 : *left == *right)
                       : !left && !right;
        };
        std::optional<ON_XMLNode> merged;
        const auto restore = [&](const ON_wString& name, const std::optional<ON_XMLVariant>& original, const std::optional<ON_XMLVariant>& replacement) -> std::expected<void, values::Rhino_error> {
            const auto edit = [&] {
                auto& node = merged ? *merged : merged.emplace(live_parameters.Node());
                return values::require(
                    original ? ON_XMLParameters{node}.SetParam(name.Array(), *original) != nullptr : node.RemoveChild(node.GetNamedChild(name.Array())), values::Rhino_error::declined);
            };
            return !equal(original, replacement) && equal(parameter(live_parameters, name), replacement) ? edit() : std::expected<void, values::Rhino_error>{};
        };
        return each_parameter(applied_parameters, [&](const ON_wString& name, const ON_XMLVariant& value) { return restore(name, parameter(prior_parameters, name), value); })
            .and_then([&] {
                return each_parameter(prior_parameters, [&](const ON_wString& name, const ON_XMLVariant& value) {
                    return parameter(applied_parameters, name) ? std::expected<void, values::Rhino_error>{} : restore(name, value, std::nullopt);
                });
            })
            .and_then([&] { return values::require(!merged || current.SetAllParameters(ON_PostEffectParams{*merged}), values::Rhino_error::declined); });
    });
}

auto run_effects(IRhRdkRenderWindow& window, const rhino_effect_run& spec, const rhino_pixels& output) -> std::expected<void, values::Rhino_error> {
    return values::build_from(
        [&](IRhRdkPostEffectPipeline::ExecuteContexts context, std::span<std::uint8_t> pixels) {
            const auto [left, top, width, height] = output.region;
            const auto region = ON_4iRect{left, top, left + width, top + height};
            const auto histograms = static_cast<IRhRdkPostEffectPipeline::Histograms>(spec.histograms);
            const auto disabled = flag_mask<rhino_render_stage_flags> & ~std::to_underlying(spec.stages);
            const std::unique_ptr<IRhRdkPostEffectPipeline> pipeline{IRhRdkPostEffectPipeline::New(window, std::bit_cast<ON_UUID>(spec.showing_channel), static_cast<int>(disabled))};
            return values::present(pipeline.get(), values::Rhino_error::missing)
                .and_then([&](IRhRdkPostEffectPipeline& held) { return values::require(held.Execute(region, spec.rendering, context, histograms), values::Rhino_error::declined); })
                .and_then([&] { return values::present(pipeline->GetChannelForRead(std::bit_cast<ON_UUID>(spec.output_channel), 0U), values::Rhino_error::missing); })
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
    const auto dispose = [session] { return session_of(session).transform(&IRhRdkRenderSession::Dispose); };
    values::contain([&] { values::on_main_thread() ? std::invoke_r<void>(dispose) : values::post(dispose); });
}

extern "C" rhino_status rhino_render_window_view_read(rhino_uuid session, rhino_render_view* view) noexcept {
    return values::boundary(
        [session](rhino_render_view& target) { return window_of(session).and_then([&](const IRhRdkRenderWindow& window) { return read_camera(window.View(), values::borrowed(static_cast<ON_Viewport*>(target.viewport)), target); }); },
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

extern "C" rhino_status rhino_render_window_publish(rhino_uuid session, const rhino_region* _Nullable region) noexcept {
    return values::boundary([=] {
        return values::require_main_thread().and_then([&] { return window_of(session); }).and_then([&](IRhRdkRenderWindow& window) {
            const auto publish = [&](const rhino_region& area) {
                const auto [x, y, width, height] = area;
                return values::require(fits(area, window.Size()), values::Rhino_error::out_of_range)
                    .transform([&] { window.InvalidateArea({x, y, x + width, y + height}); });
            };
            const auto area = values::borrowed(region);
            return area ? publish(*area) : std::expected<void, values::Rhino_error>{}.transform([&] { window.Invalidate(); });
        });
    });
}

extern "C" rhino_status rhino_render_window_finish(rhino_uuid session, rhino_render_outcome outcome) noexcept {
    return values::boundary([=] {
        return session_of(session).and_then([outcome](IRhRdkRenderSession& held) -> std::expected<void, values::Rhino_error> {
            using enum IRhRdkRenderWindow::RenderResult;
            const auto finish = [&held](IRhRdkRenderWindow::RenderResult result) {
                held.RenderWindow().EndAsyncRender(result);
                return std::expected<void, values::Rhino_error>{};
            };
            switch (outcome) {
            case rhino_render_outcome_completed:
                return finish(Completed);
            case rhino_render_outcome_canceled:
                held.SetWasCanceled();
                return finish(Completed);
            case rhino_render_outcome_failed:
                return finish(Failed);
            }
            return std::unexpected{values::Rhino_error::invalid};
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
                            return values::require(parameters.SetParam(key, value) && effects.AddPostEffect(type, identifier, label, parameters, type != ON_PostEffect::Types::ToneMapping, on, shown),
                                values::Rhino_error::declined);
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

extern "C" rhino_status rhino_post_effect_parameters_restore(void* current, const void* prior, const void* applied, rhino_uuid id) noexcept {
    return values::boundary(
        [identifier = std::bit_cast<ON_UUID>(id)](ON_PostEffects& live, const ON_PostEffects& before, const ON_PostEffects& written) {
            return values::build_from(restore_parameters,
                values::present(live.PostEffectFromId(identifier), values::Rhino_error::missing),
                values::present(before.PostEffectFromId(identifier), values::Rhino_error::missing),
                values::present(written.PostEffectFromId(identifier), values::Rhino_error::missing));
        },
        values::borrowed(static_cast<ON_PostEffects*>(current)),
        values::borrowed(static_cast<const ON_PostEffects*>(prior)),
        values::borrowed(static_cast<const ON_PostEffects*>(applied)));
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
