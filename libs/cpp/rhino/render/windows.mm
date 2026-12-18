#include "rhino/render/windows.h"

#include <Accelerate/Accelerate.h>
#include <RhRdkPlugIn.h>
#include <RhRdkSdkRender.h>
#include <RhinoSdkRenderFrame.h>
#include <RhinoSdkRenderOverlays.h>
#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <ranges>
#include <span>
#include <type_traits>
#include <utility>
#include <vector>

#include "rhino/render/holds.hpp"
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

constexpr auto file_results = values::Correspondence{
    values::Row{.encoded = rhino_render_file_result_success, .decoded = IRhRdkRenderWindow::FileResult::Success},
    values::Row{.encoded = rhino_render_file_result_open_read_fail, .decoded = IRhRdkRenderWindow::FileResult::OpenReadFail},
    values::Row{.encoded = rhino_render_file_result_open_write_fail, .decoded = IRhRdkRenderWindow::FileResult::OpenWriteFail},
    values::Row{.encoded = rhino_render_file_result_read_fail, .decoded = IRhRdkRenderWindow::FileResult::ReadFail},
    values::Row{.encoded = rhino_render_file_result_write_fail, .decoded = IRhRdkRenderWindow::FileResult::WriteFail},
    values::Row{.encoded = rhino_render_file_result_read_exception, .decoded = IRhRdkRenderWindow::FileResult::ReadException},
    values::Row{.encoded = rhino_render_file_result_write_exception, .decoded = IRhRdkRenderWindow::FileResult::WriteException},
    values::Row{.encoded = rhino_render_file_result_wrong_renderer, .decoded = IRhRdkRenderWindow::FileResult::WrongRenderer}
};

constexpr auto effect_contexts = values::Correspondence{
    values::Row{.encoded = rhino_effect_context_production, .decoded = IRhRdkPostEffectPipeline::ExecuteContexts::ProductionRendering},
    values::Row{.encoded = rhino_effect_context_realtime, .decoded = IRhRdkPostEffectPipeline::ExecuteContexts::RealtimeRendering},
    values::Row{.encoded = rhino_effect_context_viewport, .decoded = IRhRdkPostEffectPipeline::ExecuteContexts::ViewportDisplay},
    values::Row{.encoded = rhino_effect_context_thumbnail, .decoded = IRhRdkPostEffectPipeline::ExecuteContexts::ThumbnailCreation},
    values::Row{.encoded = rhino_effect_context_hdr, .decoded = IRhRdkPostEffectPipeline::ExecuteContexts::ConvertingToHDR}
};

constexpr auto post_effect_stages = values::Correspondence{
    values::Row{.encoded = rhino_post_effect_stage_early, .decoded = ON_PostEffect::Types::Early},
    values::Row{.encoded = rhino_post_effect_stage_tone_mapping, .decoded = ON_PostEffect::Types::ToneMapping},
    values::Row{.encoded = rhino_post_effect_stage_late, .decoded = ON_PostEffect::Types::Late}
};

constexpr std::array effect_stages{
    values::Row{.encoded = rhino_render_stage_flags_early, .decoded = IRhRdkPostEffectPipeline::CreationFlags_DisableEarlyPostEffects},
    values::Row{.encoded = rhino_render_stage_flags_tone_mapping, .decoded = IRhRdkPostEffectPipeline::CreationFlags_DisableToneMappingPostEffects},
    values::Row{.encoded = rhino_render_stage_flags_late, .decoded = IRhRdkPostEffectPipeline::CreationFlags_DisableLatePostEffects},
    values::Row{.encoded = rhino_render_stage_flags_gamma, .decoded = IRhRdkPostEffectPipeline::CreationFlags_DisableGamma}
};

constexpr int region_minimum{16};

constexpr auto session_statuses = values::Correspondence{
    values::Row{.encoded = rhino_render_session_status_quiescent, .decoded = IRhRdkRenderSession::Status::Quiescent},
    values::Row{.encoded = rhino_render_session_status_initializing, .decoded = IRhRdkRenderSession::Status::Initializing},
    values::Row{.encoded = rhino_render_session_status_rendering, .decoded = IRhRdkRenderSession::Status::Rendering},
    values::Row{.encoded = rhino_render_session_status_paused, .decoded = IRhRdkRenderSession::Status::Paused},
    values::Row{.encoded = rhino_render_session_status_completed, .decoded = IRhRdkRenderSession::Status::Completed},
    values::Row{.encoded = rhino_render_session_status_canceled, .decoded = IRhRdkRenderSession::Status::Canceled},
    values::Row{.encoded = rhino_render_session_status_aborted, .decoded = IRhRdkRenderSession::Status::Aborted},
    values::Row{.encoded = rhino_render_session_status_failed, .decoded = IRhRdkRenderSession::Status::Failed},
    values::Row{.encoded = rhino_render_session_status_reusing, .decoded = IRhRdkRenderSession::Status::Reusing},
    values::Row{.encoded = rhino_render_session_status_disposed, .decoded = IRhRdkRenderSession::Status::Disposed},
    values::Row{.encoded = rhino_render_session_status_deleted, .decoded = IRhRdkRenderSession::Status::Deleted},
    values::Row{.encoded = rhino_render_session_status_waiting, .decoded = IRhRdkRenderSession::Status::Waiting}
};

constexpr auto session_orders = values::Correspondence{
    values::Row{.encoded = rhino_render_session_order_most_recent, .decoded = frs_most_recent}, values::Row{.encoded = rhino_render_session_order_oldest, .decoded = frs_oldest}
};

constexpr std::array<std::uint8_t, 4> rgba_from_bgra{2U, 1U, 0U, 3U};

constexpr auto mirrors = [](const auto& rows) static { return std::ranges::all_of(rows, [](const auto& row) static { return std::to_underlying(row.encoded) == std::to_underlying(row.decoded); }); };

static_assert(mirrors(std::array{
    values::Row{.encoded = rhino_post_effect_stage_early, .decoded = ON_PostEffect::Types::Early},
    values::Row{.encoded = rhino_post_effect_stage_tone_mapping, .decoded = ON_PostEffect::Types::ToneMapping},
    values::Row{.encoded = rhino_post_effect_stage_late, .decoded = ON_PostEffect::Types::Late}
}));

static_assert(mirrors(std::array{
    values::Row{.encoded = rhino_overlay_features_flags_points, .decoded = ROF_POINTS},
    values::Row{.encoded = rhino_overlay_features_flags_lights, .decoded = ROF_LIGHTS},
    values::Row{.encoded = rhino_overlay_features_flags_mesh_wires, .decoded = ROF_MESHWIRES},
    values::Row{.encoded = rhino_overlay_features_flags_isocurves, .decoded = ROF_ISOS},
    values::Row{.encoded = rhino_overlay_features_flags_edges, .decoded = ROF_EDGES},
    values::Row{.encoded = rhino_overlay_features_flags_text, .decoded = ROF_TEXT},
    values::Row{.encoded = rhino_overlay_features_flags_curves, .decoded = ROF_CURVES},
    values::Row{.encoded = rhino_overlay_features_flags_annotations, .decoded = ROF_ANNOTATIONS},
    values::Row{.encoded = rhino_overlay_features_flags_subd_wires, .decoded = ROF_SUBDWIRES},
    values::Row{.encoded = rhino_overlay_features_flags_section_fill, .decoded = ROF_SECTION_FILL},
    values::Row{.encoded = rhino_overlay_features_flags_section_boundary, .decoded = ROF_SECTION_BOUNDARY}
}));

static_assert(mirrors(std::array{
    values::Row{.encoded = rhino_effect_histogram_flags_none, .decoded = IRhRdkPostEffectPipeline::eHistogram_None},
    values::Row{.encoded = rhino_effect_histogram_flags_before_early, .decoded = IRhRdkPostEffectPipeline::eHistogram_BeforeEarlyEffects},
    values::Row{.encoded = rhino_effect_histogram_flags_before_tone_mapping, .decoded = IRhRdkPostEffectPipeline::eHistogram_BeforeToneMapping},
    values::Row{.encoded = rhino_effect_histogram_flags_after_tone_mapping, .decoded = IRhRdkPostEffectPipeline::eHistogram_AfterToneMapping},
    values::Row{.encoded = rhino_effect_histogram_flags_after_late, .decoded = IRhRdkPostEffectPipeline::eHistogram_AfterLateEffects}
}));

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WINDOWS]

auto window_of(rhino_uuid session) -> std::expected<std::reference_wrapper<IRhRdkRenderWindow>, values::Rhino_error> {
    return require_rdk(values::Rhino_error::missing).and_then([session] { return values::present(RhRdkFindRenderWindow(std::bit_cast<ON_UUID>(session)), values::Rhino_error::missing); });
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
        focal_blurs.decode(given.blur));
}

// --- [FILES]

template <auto Write>
auto write_file(rhino_uuid session, const rhino_text& filename, const auto&... settings) -> std::expected<rhino_render_file_result, values::Rhino_error> {
    return values::terminated_text(filename).and_then([&](const ON_wString& path) {
        return values::require(!path.IsEmpty(), values::Rhino_error::invalid).and_then([session] { return window_of(session); }).and_then([&](const IRhRdkRenderWindow& window) {
            return values::present(file_results.encode(std::invoke(Write, window, path.Array(), settings...)), values::Rhino_error::unsupported);
        });
    });
}

// --- [CHANNELS]

auto pixel_order(const ON_UUID& channel) -> ComponentOrder {
    return channel == IRhRdkRenderWindow::chanRGBA || channel == IRhRdkRenderWindow::chanWireframeRGBA || channel == IRhRdkRenderWindow::chanWireframePointsRGBA
                   || channel == IRhRdkRenderWindow::chanWireframeIsocurvesRGBA || channel == IRhRdkRenderWindow::chanWireframeCurvesRGBA || channel == IRhRdkRenderWindow::chanWireframeAnnotationsRGBA
               ? ComponentOrder::RGBA
           : channel == IRhRdkRenderWindow::chanRGB || channel == IRhRdkRenderWindow::chanAlbedoRGB || channel == IRhRdkRenderWindow::chanNormalXYZ ? ComponentOrder::RGB
                                                                                                                                                    : ComponentOrder::Irrelevant;
}

auto layout(const rhino_pixels& block, ON_2iSize extent, unsigned int pixel_size) -> std::expected<int, values::Rhino_error> {
    const auto [left, top, width, height] = block.region;
    return values::all(values::require(!block.bottom_up, values::Rhino_error::unsupported),
        values::require(block.pixel_size == pixel_size && pixel_size != 0U, values::Rhino_error::mismatched),
        values::require(
            left >= 0 && top >= 0 && width > 0 && height > 0 && left <= extent.cx && top <= extent.cy && width <= extent.cx - left && height <= extent.cy - top, values::Rhino_error::out_of_range))
        .and_then([&] {
            const auto row = static_cast<std::size_t>(width) * pixel_size;
            const auto available = block.length >= row;
            return values::require(
                available && std::in_range<int>(block.stride) && block.stride >= row && static_cast<std::size_t>(height - 1) <= (block.length - row) / block.stride, values::Rhino_error::out_of_range)
                .transform([&] { return static_cast<int>(block.stride); });
        });
}

auto exchange(IRhRdkRenderWindow::IChannelEx& channel, const rhino_region& region, int stride, std::same_as<std::span<const std::uint8_t>> auto pixels) -> bool {
    return channel.SetValueRect(region.x, region.y, region.width, region.height, stride, pixel_order(channel.Id()), pixels.data());
}

auto exchange(const IRhRdkRenderWindow::IChannelEx& channel, const rhino_region& region, int stride, std::span<std::uint8_t> pixels) -> bool {
    return channel.GetValueRect(region.x, region.y, region.width, region.height, stride, pixel_order(channel.Id()), pixels.data());
}

auto transfer_pixels(values::One_of<IRhRdkRenderWindow::IChannelEx, const IRhRdkRenderWindow::IChannelEx> auto& channel, const rhino_pixels& block, auto pixels)
    -> std::expected<void, values::Rhino_error> {
    return layout(block, {channel.Width(), channel.Height()}, channel.PixelSize()).and_then([&](int stride) {
        return values::require(exchange(channel, block.region, stride, pixels), values::Rhino_error::declined);
    });
}

template <typename Byte>
auto transfer_pixels(values::One_of<IRhRdkRenderWindow::IChannel, const IRhRdkRenderWindow::IChannel> auto& channel, const rhino_pixels& block, std::span<Byte> pixels)
    -> std::expected<void, values::Rhino_error> {
    return values::present(dynamic_cast<std::conditional_t<std::is_const_v<Byte>, IRhRdkRenderWindow::IChannelEx, const IRhRdkRenderWindow::IChannelEx>*>(&channel), values::Rhino_error::mismatched)
        .and_then([&](auto held) { return transfer_pixels(held.get(), block, pixels); });
}

template <typename Byte>
auto transfer_pixels(values::One_of<IRhRdkPostEffectPipeline::IChannel, const IRhRdkPostEffectPipeline::IChannel> auto& channel, const rhino_pixels& block, std::span<Byte> pixels)
    -> std::expected<void, values::Rhino_error> {
    return values::present(channel.CPU(), values::Rhino_error::unsupported).and_then([&](auto cpu) { return transfer_pixels(cpu.get(), block, pixels); });
}

auto use_channel(IRhRdkRenderWindow& window, const ON_UUID& id, auto operate) -> std::expected<void, values::Rhino_error> {
    const auto held = std::unique_ptr<IRhRdkRenderWindow::IChannel, decltype([](IRhRdkRenderWindow::IChannel* opened) static { opened->Close(); })>{window.OpenChannel(id)};
    return values::present(dynamic_cast<IRhRdkRenderWindow::IChannelEx*>(held.get()), values::Rhino_error::missing).and_then(std::move(operate));
}

template <typename Byte>
auto transfer_channel(const rhino_channel_source& from, const rhino_pixels& block) -> std::expected<void, values::Rhino_error> {
    return values::elements_of(static_cast<Byte*>(block.data), block.length).and_then([&](std::span<Byte> bytes) {
        const auto lent = [&]<typename Source>(std::type_identity<Source>) {
            return values::present(static_cast<std::conditional_t<std::is_const_v<Byte>, Source, const Source>*>(from.source), values::Rhino_error::invalid).and_then([&](auto held) {
                return transfer_pixels(held.get(), block, bytes);
            });
        };
        return values::visit_enumerator(from.kind,
            values::Overloaded{
                [&](magic_enum::enum_constant<rhino_channel_source_kind_window>) {
                    return window_of(from.session).and_then([&](IRhRdkRenderWindow& window) {
                        return use_channel(window, std::bit_cast<ON_UUID>(from.channel), [&](IRhRdkRenderWindow::IChannelEx& held) { return transfer_pixels(held, block, bytes); });
                    });
                },
                [&](magic_enum::enum_constant<rhino_channel_source_kind_channel>) { return lent(std::type_identity<IRhRdkRenderWindow::IChannel>{}); },
                [&](magic_enum::enum_constant<rhino_channel_source_kind_effect>) { return lent(std::type_identity<IRhRdkPostEffectPipeline::IChannel>{}); }
            });
    });
}

// --- [EFFECTS]

auto run_effects(IRhRdkRenderWindow& window, const rhino_effect_run& spec, const rhino_pixels& output) -> std::expected<void, values::Rhino_error> {
    return values::build_from(
        [&](IRhRdkPostEffectPipeline::ExecuteContexts context, std::span<std::uint8_t> pixels) {
            const auto disabled = std::ranges::fold_left(
                effect_stages, 0U, [&](unsigned int flags, const auto& stage) { return (spec.stages & stage.encoded) == 0U ? flags | static_cast<unsigned int>(stage.decoded) : flags; });
            const auto showing = std::bit_cast<ON_UUID>(spec.showing_channel);
            const auto result = std::bit_cast<ON_UUID>(spec.output_channel);
            const auto [left, top, width, height] = output.region;
            const auto region = ON_4iRect{left, top, left + width, top + height};
            const auto histograms = static_cast<IRhRdkPostEffectPipeline::Histograms>(spec.histograms);
            const std::unique_ptr<IRhRdkPostEffectPipeline> pipeline{IRhRdkPostEffectPipeline::New(window, showing, static_cast<int>(disabled))};
            return values::present(pipeline.get(), values::Rhino_error::missing)
                .and_then([&](IRhRdkPostEffectPipeline& held) { return values::require(held.Execute(region, spec.rendering, context, histograms), values::Rhino_error::declined); })
                .and_then([&] { return values::present(pipeline->GetChannelForRead(result, 0U), values::Rhino_error::missing); })
                .and_then([&](const IRhRdkPostEffectPipeline::IChannel& read) { return transfer_pixels(read, output, pixels); });
        },
        values::all(values::flag_set_of(spec.stages), values::flag_set_of(spec.histograms), layout(output, window.Size(), output.pixel_size)).and_then([&] {
            return effect_contexts.decode(spec.context);
        }),
        values::elements_of(static_cast<std::uint8_t*>(output.data), output.length));
}

// --- [OVERLAYS]

auto copy_overlay(const rhino_pixels& from, const rhino_pixels& into, std::invocable<const vImage_Buffer&, const vImage_Buffer&> auto convert) -> std::expected<void, values::Rhino_error> {
    return values::require(from.region.width == into.region.width && from.region.height == into.region.height, values::Rhino_error::mismatched).and_then([&] {
        return values::build_from(
            [&](auto sources, auto targets) {
                const auto copy = [&](void* source, void* target, vImagePixelCount height, std::size_t source_stride, std::size_t target_stride) {
                    const vImage_Buffer read{.data = source, .height = height, .width = static_cast<vImagePixelCount>(from.region.width), .rowBytes = source_stride};
                    const vImage_Buffer written{.data = target, .height = height, .width = read.width, .rowBytes = target_stride};
                    return values::require(std::invoke(convert, read, written) == kvImageNoError, values::Rhino_error::failed);
                };
                return from.bottom_up == into.bottom_up ? copy(from.data, into.data, static_cast<vImagePixelCount>(from.region.height), from.stride, into.stride)
                                                        : values::each(std::views::zip(sources, targets), [&](const auto& pair) {
                                                              const auto& [source, target] = pair;
                                                              return copy(source.data(), target.data(), 1U, source.size(), target.size());
                                                          });
            },
            values::rows_of(from),
            values::rows_of(into));
    });
}

auto overlay(const rhino_render_overlay& spec, const rhino_pixels& output) -> std::expected<void, values::Rhino_error> {
    const auto [left, top, width, height] = output.region;
    return values::build_from(
        [&](const ON_3dmView& view, const CRhinoDoc& doc, const CDisplayPipelineAttributes& attributes, rhino_overlay_features_flags mask) {
            const auto flags = std::to_underlying(mask);
            constexpr unsigned int sections = ROF_SECTION_FILL | ROF_SECTION_BOUNDARY;
            const bool combine = (flags & ROF_EDGES) == 0U || (flags & sections) != 0U;
            const auto colored = +[](const vImage_Buffer& image, const vImage_Buffer& block) static { return vImagePermuteChannels_ARGB8888(&image, &block, rgba_from_bgra.data(), kvImageDoNotTile); };
            const auto covered = +[](const vImage_Buffer& image, const vImage_Buffer& block) static { return vImageExtractChannel_ARGB8888(&image, &block, rgba_from_bgra.back(), kvImageDoNotTile); };
            const auto shown = [&](CRhinoDib& image, auto convert) {
                return values::read_dib_pixels(image, [&](const rhino_pixels& from) { return copy_overlay(from, output, convert); }, rhino_pixel_format_bgra8);
            };
            const auto render_dib = [&](std::uint32_t expected_pixel_size, auto finish) {
                return values::all(values::require(output.pixel_size == expected_pixel_size, values::Rhino_error::mismatched),
                    values::require(left == 0 && top == 0 && width > 0 && height > 0, values::Rhino_error::out_of_range))
                    .and_then([&] { return values::rows_of(output); })
                    .and_then([&](auto rows) -> std::expected<void, values::Rhino_error> {
                        const auto empty = [&] -> std::expected<void, values::Rhino_error> {
                            std::ranges::for_each(rows, [](std::span<std::byte> row) static { std::ranges::fill(row, std::byte{}); });
                            return {};
                        };
                        const auto rendered = [&] {
                            CRhinoRenderOverlays overlays{doc};
                            CRhinoDib dib;
                            return values::require(overlays.CreateOverlays(view, attributes, width, height, flags, combine), values::Rhino_error::failed)
                                .and_then([&] { return values::require(overlays.GetOverlay(dib, flags) && dib.IsAllocated(), values::Rhino_error::missing); })
                                .and_then([&] { return values::require(dib.Width() == width && (dib.Height() == height || dib.Height() == -height), values::Rhino_error::mismatched); })
                                .and_then([&] { return values::require(dib.ColorDepth() == 32, values::Rhino_error::unsupported); })
                                .and_then([&] { return std::invoke(finish, overlays, dib); });
                        };
                        return flags != 0U ? rendered() : spec.format == rhino_overlay_format_combined ? std::expected<void, values::Rhino_error>{} : empty();
                    });
            };
            return values::visit_enumerator(spec.format,
                values::Overloaded{
                    [&](magic_enum::enum_constant<rhino_overlay_format_rgba>) { return render_dib(4U, [&](const CRhinoRenderOverlays&, CRhinoDib& dib) { return shown(dib, colored); }); },
                    [&](magic_enum::enum_constant<rhino_overlay_format_coverage>) { return render_dib(1U, [&](const CRhinoRenderOverlays&, CRhinoDib& dib) { return shown(dib, covered); }); },
                    [&](magic_enum::enum_constant<rhino_overlay_format_combined>) {
                        return render_dib(4U, [&](CRhinoRenderOverlays& overlays, const CRhinoDib& dib) {
                            CRhinoDib image{width, height, 32};
                            return values::writable_dib_pixels(image)
                                .and_then([&](const rhino_pixels& under) { return copy_overlay(output, under, colored); })
                                .and_then([&] { return values::require(overlays.CombineOverlays(dib, image), values::Rhino_error::declined); })
                                .and_then([&] { return shown(image, colored); });
                        });
                    }
                });
        },
        view_of(spec.view),
        values::document_of(spec.document),
        values::display_attributes_of(spec.mode),
        values::flag_set_of(spec.features));
}

// --- [SESSIONS]

auto renderer_of(const ON_UUID& id) -> std::expected<std::reference_wrapper<CRhinoRenderPlugIn>, values::Rhino_error> {
    return ON_UuidIsNil(id) ? values::present(RhinoApp().CurrentRenderPlugIn(), values::Rhino_error::missing)
                            : values::require(CRhinoPlugIn::LoadPlugIn(id, true, false) >= 0, values::Rhino_error::declined)
                                  .and_then([&] { return values::present(CRhinoPlugIn::GetLoadedPlugIn(id), values::Rhino_error::missing); })
                                  .and_then([](const CRhinoPlugInRecord& record) static { return values::present(CRhinoRenderPlugIn::Cast(record.PlugIn()), values::Rhino_error::unsupported); });
}

auto start(CRhinoRenderPlugIn& renderer, CRhinoDoc& doc, rhino_render_region_output output, const rhino_render_request& asked) -> std::expected<CRhinoCommand::result, values::Rhino_error> {
    const auto [left, top, width, height] = asked.area;
    CRhinoCommandContext context{doc};
    context.m_style = asked.scripted ? CRhinoCommandContext::script_ui : CRhinoCommandContext::interactive_ui;
    return asked.view == 0U
               ? values::require(left == 0 && top == 0 && width == 0 && height == 0 && output == rhino_render_region_output_window, values::Rhino_error::unsupported).transform([&] {
                     return renderer.Render(context, asked.preview);
                 })
               : values::view_of(asked.view).and_then([&](CRhinoView& view) {
                     const auto port = view.ActiveViewport().VP().ScreenPortSize();
                     return values::all(values::require(view.DocumentRuntimeSerialNumber() == context.m_rhino_doc_sn, values::Rhino_error::mismatched),
                         values::require(
                             left >= 0 && top >= 0 && width >= region_minimum && height >= region_minimum && left <= port.cx && top <= port.cy && width <= port.cx - left && height <= port.cy - top,
                             values::Rhino_error::out_of_range))
                         .transform([&] {
                             RECT rectangle{.left = left, .top = top, .right = left + width, .bottom = top + height};
                             return renderer.RenderWindow(context, asked.preview, &view, &rectangle, output == rhino_render_region_output_viewport, output == rhino_render_region_output_enlarged);
                         });
                 });
}

auto frame_session(IRhinoSdkRenderFrame* const frame) -> std::optional<IRhRdkRenderSession&> {
    return values::borrowed(dynamic_cast<IRhinoSdkRenderFrameEx*>(frame)).and_then([](IRhinoSdkRenderFrameEx& held) static { return values::borrowed(held.RenderSession()); });
}

auto unique_frame_session(const CRhinoDoc& document, auto matches) -> std::optional<IRhRdkRenderSession&> {
    const auto frames = IRhinoSdkRenderFrame::RenderFrames(document);
    auto matching = std::span{frames} | std::views::transform(frame_session) | std::views::filter([&](const auto& held) { return held && matches(*held); });
    const auto first = matching.begin();
    return first != matching.end()
                   && std::ranges::none_of(std::ranges::subrange{std::ranges::next(first), matching.end()}, [&](const auto& other) { return other->RenderSessionId() != (*first)->RenderSessionId(); })
               ? *first
               : std::nullopt;
}

auto launched(CRhinoRenderPlugIn& renderer, CRhinoDoc& doc, rhino_render_region_output output, const rhino_render_request& request) -> std::expected<rhino_render_launch, values::Rhino_error> {
    const auto engine = renderer.PlugInID();
    const auto serial = doc.RuntimeSerialNumber();
    constexpr unsigned int flags = static_cast<unsigned int>(frs_most_recent) | static_cast<unsigned int>(frs_quiescent_ok) | static_cast<unsigned int>(frs_initializing_ok);
    const auto matches = [&](const IRhRdkRenderSession& candidate) { return candidate.RhinoDocSerialNumber() == serial && candidate.RenderEngineId() == engine; };
    const auto latest = [&] { return values::borrowed(RhRdkFindRenderSession(engine, flags)); };
    const auto shown = IRhinoSdkRenderFrame::RenderFrames(doc);
    auto before = std::span{shown}
                  | std::views::transform(frame_session)
                  | std::views::filter([&](const auto& candidate) { return candidate && matches(*candidate); })
                  | std::views::transform([](const auto& candidate) static { return candidate->RenderSessionId(); })
                  | std::ranges::to<std::vector>();
    std::ranges::for_each(latest(), [&](const IRhRdkRenderSession& prior) { before.push_back(prior.RenderSessionId()); });
    return start(renderer, doc, output, request).transform([&](CRhinoCommand::result code) {
        const auto eligible = [&](const IRhRdkRenderSession& candidate) { return matches(candidate) && !std::ranges::contains(before, candidate.RenderSessionId()); };
        const auto found = [&] -> std::optional<IRhRdkRenderSession&> {
            const auto recent = latest();
            return recent && eligible(*recent)
                       ? recent
                       : values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(serial)).and_then([&](const CRhinoDoc& related) { return unique_frame_session(related, eligible); });
        };
        const auto id = code == CRhinoCommand::success ? found().transform(&IRhRdkRenderSession::RenderSessionId).value_or(ON_nil_uuid) : ON_nil_uuid;
        return rhino_render_launch{.session = std::bit_cast<rhino_uuid>(id), .command_result = static_cast<std::uint32_t>(code)};
    });
}

auto session_of(const ON_UUID& id, std::optional<unsigned int> renderer = {}, unsigned int document = 0U) -> std::expected<std::reference_wrapper<IRhRdkRenderSession>, values::Rhino_error> {
    return values::require_main_thread().and_then([] { return require_rdk(values::Rhino_error::missing); }).and_then([&] {
        const auto found = values::borrowed(renderer ? RhRdkFindRenderSession(id, *renderer) : RhRdkFindRenderSession(id));
        const auto matches = [&](const IRhRdkRenderSession& held) { return document == 0U || held.RhinoDocSerialNumber() == document; };
        const auto related = [&](unsigned int flags) {
            const auto doc = values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(document));
            const auto eligible = [&](const IRhRdkRenderSession& held) {
                using enum IRhRdkRenderSession::Status;
                const auto phase = held.GetStatus();
                return held.RenderEngineId() == id && matches(held) && phase != Disposed && phase != Deleted && (phase != Quiescent || (flags & frs_quiescent_ok) != 0U)
                       && (phase != Initializing || (flags & frs_initializing_ok) != 0U);
            };
            return doc.and_then([&](const CRhinoDoc& held) {
                const auto top = frame_session(IRhinoSdkRenderFrame::TopRenderFrame(held));
                return top && eligible(*top) ? top : unique_frame_session(held, eligible);
            });
        };
        const auto selected = found && matches(*found) ? found : renderer && document != 0U && (*renderer & frs_most_recent) != 0U ? related(*renderer) : std::nullopt;
        return values::present(selected ? std::addressof(*selected) : nullptr, values::Rhino_error::missing);
    });
}

auto playback(const IRhRdkRenderSession& session, IRhRdkRenderSession::Status status, auto operate) -> bool {
    using enum IRhRdkRenderSession::Status;
    const auto apply = [&](auto& renderer) { return renderer.SupportsPause() && std::invoke(operate, renderer); };
    return (status == Rendering || status == Paused)
           && values::borrowed(session.AsyncRenderContext()).transform(apply).or_else([&] { return values::borrowed(session.SdkRender()).transform(apply); }).value_or(false);
}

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
                        return require_rdk(values::Rhino_error::declined)
                            .and_then([&doc] { return values::present(RhRdkNewRenderSession(doc, ON_nil_uuid), values::Rhino_error::declined); })
                            .and_then([&](IRhRdkRenderSession& opened) {
                                auto rollback = boost::scope::make_scope_exit([&opened] noexcept { values::contain([&opened] { opened.Dispose(); }); });
                                IRhRdkRenderWindow& window = opened.RenderWindow();
                                window.SetView(camera);
                                return values::require(window.SetSize(ON_2iSize{width, height}), values::Rhino_error::declined).transform([&] {
                                    const auto id = std::bit_cast<rhino_uuid>(opened.RenderSessionId());
                                    rollback.set_active(false);
                                    return id;
                                });
                            });
                    },
                    values::document_of(document),
                    view_of(given));
            });
        },
        values::borrowed(view));
}

extern "C" void rhino_render_window_destroy(rhino_uuid session) noexcept {
    const auto dispose = [id = std::bit_cast<ON_UUID>(session)] {
        values::contain([id] {
            return require_rdk(values::Rhino_error::missing)
                .and_then([id] { return values::present(RhRdkFindRenderSession(id), values::Rhino_error::missing); })
                .transform([](IRhRdkRenderSession& found) { found.Dispose(); });
        });
    };
    values::contain([&] { values::on_main_thread() ? dispose() : values::post(dispose); });
}

extern "C" rhino_status rhino_render_window_view_read(rhino_uuid session, rhino_render_view* view) noexcept {
    return values::boundary(
        [session](rhino_render_view& target) {
            return window_of(session).and_then([&](const IRhRdkRenderWindow& window) {
                const auto source = window.View();
                return values::build_from(
                    [&](ON_Viewport& viewport, rhino_focal_blur blur) {
                        viewport = source.m_vp;
                        target = rhino_render_view{
                            .viewport = &viewport,
                            .blur_distance = source.FocalBlurDistance(),
                            .blur_aperture = source.FocalBlurAperture(),
                            .blur_jitter = source.FocalBlurJitter(),
                            .blur_samples = source.FocalBlurSampleCount(),
                            .blur = blur
                        };
                    },
                    values::present(static_cast<ON_Viewport*>(target.viewport), values::Rhino_error::invalid),
                    values::present(focal_blurs.encode(source.FocalBlurMode()), values::Rhino_error::unsupported));
            });
        },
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
        return values::build_from(
            [](IRhRdkRenderSession& held, rhino_render_outcome result) static {
                using enum IRhRdkRenderWindow::RenderResult;
                const auto outcome_of = [&held](rhino_render_outcome status) {
                    switch (status) {
                    case rhino_render_outcome_completed:
                        return Completed;
                    case rhino_render_outcome_canceled:
                        held.SetWasCanceled();
                        return Completed;
                    case rhino_render_outcome_failed:
                        return Failed;
                    }
                    std::unreachable();
                };
                held.RenderWindow().EndAsyncRender(outcome_of(result));
            },
            require_rdk(values::Rhino_error::missing).and_then([=] { return values::present(RhRdkFindRenderSession(std::bit_cast<ON_UUID>(session)), values::Rhino_error::missing); }),
            values::enumerator_of(outcome));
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
    return values::boundary(transfer_channel<std::uint8_t>, values::borrowed(source), values::borrowed(pixels));
}

extern "C" rhino_status rhino_channel_write(const rhino_channel_source* source, const rhino_pixels* pixels) noexcept {
    return values::boundary(transfer_channel<const std::uint8_t>, values::borrowed(source), values::borrowed(pixels));
}

// --- [EFFECTS]

extern "C" rhino_status rhino_post_effect_parameter_write(void* collection, rhino_post_effect_stage stage, rhino_uuid id, rhino_text name, rhino_text_pair parameter, bool on, bool shown) noexcept {
    return values::boundary(
        [&](ON_PostEffects& effects) {
            return values::build_from(
                [&](ON_PostEffect::Types type, ON_wString label, ON_wString key, ON_wString value) {
                    const auto identifier = std::bit_cast<ON_UUID>(id);
                    auto* effect = effects.PostEffectFromId(identifier);
                    const ON_XMLVariant variant{static_cast<const wchar_t*>(value)};
                    const auto add_parameter = [&] {
                        ON_PostEffectParams parameters;
                        return values::require(effect == nullptr || effect->GetAllParameters(parameters), values::Rhino_error::declined)
                            .and_then([&] { return values::require(parameters.SetParam(key, variant), values::Rhino_error::declined); })
                            .and_then([&] {
                                return values::require(effect == nullptr ? effects.AddPostEffect(type, identifier, label, parameters, type != ON_PostEffect::Types::ToneMapping, on, shown)
                                                                         : effect->SetAllParameters(parameters),
                                    values::Rhino_error::declined);
                            });
                    };
                    return values::require(effect == nullptr || effect->Type() == type, values::Rhino_error::mismatched).and_then([&] {
                        return effect != nullptr && effect->SetParameter(key, variant) ? std::expected<void, values::Rhino_error>{} : add_parameter();
                    });
                },
                post_effect_stages.decode(stage),
                values::terminated_text(name),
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

// --- [OVERLAYS]

extern "C" rhino_status rhino_render_overlay_read(const rhino_render_overlay* overlay, const rhino_pixels* pixels) noexcept {
    return values::boundary([](const rhino_render_overlay& spec, const rhino_pixels& output) static { return values::require_main_thread().and_then([&] { return render::overlay(spec, output); }); },
        values::borrowed(overlay),
        values::borrowed(pixels));
}

// --- [STARTS]

extern "C" rhino_status rhino_render_start(uint32_t document, const rhino_render_request* request, rhino_render_launch* result) noexcept {
    return values::boundary(
        values::borrowed(result),
        [document](const rhino_render_request& asked) {
            return values::require_main_thread().and_then([] static { return require_rdk(values::Rhino_error::missing); }).and_then([&] {
                return values::build_from(
                    std::bind_back(launched, std::cref(asked)), renderer_of(std::bit_cast<ON_UUID>(asked.renderer)), values::document_of(document), values::enumerator_of(asked.output));
            });
        },
        values::borrowed(request));
}

// --- [SESSIONS]

extern "C" rhino_status rhino_render_session_read(const rhino_render_session_request* request, rhino_render_session* session) noexcept {
    return values::boundary(
        values::borrowed(session),
        [](const rhino_render_session_request& asked) static {
            const auto id = std::bit_cast<ON_UUID>(asked.id);
            return session_orders.decode(asked.order)
                .and_then([&](auto order) {
                    const auto flags = static_cast<unsigned int>(order)
                                       | (asked.quiescent ? static_cast<unsigned int>(frs_quiescent_ok) : 0U)
                                       | (asked.initializing ? static_cast<unsigned int>(frs_initializing_ok) : 0U);
                    return session_of(id, asked.by_renderer ? std::optional{flags} : std::nullopt, asked.document);
                })
                .and_then([](const IRhRdkRenderSession& held) static {
                    const auto current = held.GetStatus();
                    return values::present(session_statuses.encode(current), values::Rhino_error::unsupported).transform([&](rhino_render_session_status status) {
                        return rhino_render_session{
                            .id = std::bit_cast<rhino_uuid>(held.RenderSessionId()),
                            .renderer = std::bit_cast<rhino_uuid>(held.RenderEngineId()),
                            .document = held.RhinoDocSerialNumber(),
                            .status = status,
                            .elapsed_seconds = held.ElapsedSeconds(),
                            .valuable = held.IsLastRenderingValuable(),
                            .canceled = held.WasCanceled(),
                            .can_pause = playback(held, current, [](const auto&) static { return true; }),
                            .reserved = {}
                        };
                    });
                });
        },
        values::borrowed(request));
}

extern "C" rhino_status rhino_render_session_pause(rhino_uuid id, bool paused) noexcept {
    return values::boundary([=] {
        return session_of(std::bit_cast<ON_UUID>(id)).and_then([&](IRhRdkRenderSession& session) {
            using enum IRhRdkRenderSession::Status;
            const auto current = session.GetStatus();
            const auto target = paused ? Paused : Rendering;
            const values::Overloaded sync{
                [&](CRhRdkSdkRender&) {
                    constexpr auto mark = [](IRhRdkRenderSession& held, IRhRdkRenderSession::Status next) static { held.SetStatus(next); };
                    constexpr auto keep = [](IRhRdkRenderSession&, IRhRdkRenderSession::Status) static noexcept {};
                    (session.GetStatus() == current ? mark : keep)(session, target);
                },
                [](IRhRdkAsyncRenderContext&) static noexcept {}
            };
            return values::require(current == target
                                       || playback(session,
                                           current,
                                           [&](auto& renderer) {
                                               paused ? renderer.PauseRendering() : renderer.ResumeRendering();
                                               sync(renderer);
                                               return true;
                                           }),
                values::Rhino_error::declined);
        });
    });
}

extern "C" rhino_status rhino_render_session_stop(rhino_uuid id) noexcept {
    return values::boundary([session = std::bit_cast<ON_UUID>(id)] { return session_of(session).transform([](IRhRdkRenderSession& held) static { held.StopRendering(); }); });
}

extern "C" rhino_status rhino_render_session_close(rhino_uuid id) noexcept {
    return values::boundary([session = std::bit_cast<ON_UUID>(id)] {
        return session_of(session).and_then([session](const IRhRdkRenderSession& held) {
            const auto render = values::borrowed(held.SdkRender());
            const auto close_frame = [&] {
                return values::document_of(held.RhinoDocSerialNumber()).and_then([&](const CRhinoDoc& doc) {
                    const auto frames = IRhinoSdkRenderFrame::RenderFrames(doc);
                    const auto shown = std::span{frames};
                    const auto match = std::ranges::find_if(
                        shown, [session](IRhinoSdkRenderFrame* frame) { return frame_session(frame).transform(&IRhRdkRenderSession::RenderSessionId).value_or(ON_nil_uuid) == session; });
                    return values::require(match != shown.end(), values::Rhino_error::unsupported).and_then([&] { return values::require((*match)->Destroy(), values::Rhino_error::declined); });
                });
            };
            return render && render->RenderSessionId() == session ? values::require(render->CloseWindow(), values::Rhino_error::declined) : close_frame();
        });
    });
}

}
