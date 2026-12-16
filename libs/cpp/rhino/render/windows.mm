#include "rhino/render/windows.h"

#include <Accelerate/Accelerate.h>
#include <RhinoSdkRenderOverlays.h>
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
#include <string_view>
#include <type_traits>
#include <utility>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/render/state.hpp"
#include "rhino/values/records.h"

namespace rhino::render {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto file_results = values::Correspondence{
    values::Row{.encoded = rasm_rhino_render_file_result_success, .decoded = IRhRdkRenderWindow::FileResult::Success},
    values::Row{.encoded = rasm_rhino_render_file_result_open_read_fail, .decoded = IRhRdkRenderWindow::FileResult::OpenReadFail},
    values::Row{.encoded = rasm_rhino_render_file_result_open_write_fail, .decoded = IRhRdkRenderWindow::FileResult::OpenWriteFail},
    values::Row{.encoded = rasm_rhino_render_file_result_read_fail, .decoded = IRhRdkRenderWindow::FileResult::ReadFail},
    values::Row{.encoded = rasm_rhino_render_file_result_write_fail, .decoded = IRhRdkRenderWindow::FileResult::WriteFail},
    values::Row{.encoded = rasm_rhino_render_file_result_read_exception, .decoded = IRhRdkRenderWindow::FileResult::ReadException},
    values::Row{.encoded = rasm_rhino_render_file_result_write_exception, .decoded = IRhRdkRenderWindow::FileResult::WriteException},
    values::Row{.encoded = rasm_rhino_render_file_result_wrong_renderer, .decoded = IRhRdkRenderWindow::FileResult::WrongRenderer}
};

constexpr auto effect_contexts = values::Correspondence{
    values::Row{.encoded = rasm_rhino_effect_context_production, .decoded = IRhRdkPostEffectPipeline::ExecuteContexts::ProductionRendering},
    values::Row{.encoded = rasm_rhino_effect_context_realtime, .decoded = IRhRdkPostEffectPipeline::ExecuteContexts::RealtimeRendering},
    values::Row{.encoded = rasm_rhino_effect_context_viewport, .decoded = IRhRdkPostEffectPipeline::ExecuteContexts::ViewportDisplay},
    values::Row{.encoded = rasm_rhino_effect_context_thumbnail, .decoded = IRhRdkPostEffectPipeline::ExecuteContexts::ThumbnailCreation},
    values::Row{.encoded = rasm_rhino_effect_context_hdr, .decoded = IRhRdkPostEffectPipeline::ExecuteContexts::ConvertingToHDR}
};

constexpr std::array effect_stages{
    values::Row{.encoded = rasm_rhino_render_stage_flags_early, .decoded = IRhRdkPostEffectPipeline::CreationFlags_DisableEarlyPostEffects},
    values::Row{.encoded = rasm_rhino_render_stage_flags_tone_mapping, .decoded = IRhRdkPostEffectPipeline::CreationFlags_DisableToneMappingPostEffects},
    values::Row{.encoded = rasm_rhino_render_stage_flags_late, .decoded = IRhRdkPostEffectPipeline::CreationFlags_DisableLatePostEffects},
    values::Row{.encoded = rasm_rhino_render_stage_flags_gamma, .decoded = IRhRdkPostEffectPipeline::CreationFlags_DisableGamma}
};

constexpr int region_minimum{16};

constexpr auto session_statuses = values::Correspondence{
    values::Row{.encoded = rasm_rhino_render_session_status_quiescent, .decoded = IRhRdkRenderSession::Status::Quiescent},
    values::Row{.encoded = rasm_rhino_render_session_status_initializing, .decoded = IRhRdkRenderSession::Status::Initializing},
    values::Row{.encoded = rasm_rhino_render_session_status_rendering, .decoded = IRhRdkRenderSession::Status::Rendering},
    values::Row{.encoded = rasm_rhino_render_session_status_paused, .decoded = IRhRdkRenderSession::Status::Paused},
    values::Row{.encoded = rasm_rhino_render_session_status_completed, .decoded = IRhRdkRenderSession::Status::Completed},
    values::Row{.encoded = rasm_rhino_render_session_status_canceled, .decoded = IRhRdkRenderSession::Status::Canceled},
    values::Row{.encoded = rasm_rhino_render_session_status_aborted, .decoded = IRhRdkRenderSession::Status::Aborted},
    values::Row{.encoded = rasm_rhino_render_session_status_failed, .decoded = IRhRdkRenderSession::Status::Failed},
    values::Row{.encoded = rasm_rhino_render_session_status_reusing, .decoded = IRhRdkRenderSession::Status::Reusing},
    values::Row{.encoded = rasm_rhino_render_session_status_disposed, .decoded = IRhRdkRenderSession::Status::Disposed},
    values::Row{.encoded = rasm_rhino_render_session_status_deleted, .decoded = IRhRdkRenderSession::Status::Deleted},
    values::Row{.encoded = rasm_rhino_render_session_status_waiting, .decoded = IRhRdkRenderSession::Status::Waiting}
};

constexpr auto session_orders = values::Correspondence{
    values::Row{.encoded = rasm_rhino_render_session_order_most_recent, .decoded = frs_most_recent}, values::Row{.encoded = rasm_rhino_render_session_order_oldest, .decoded = frs_oldest}
};

constexpr std::array<std::uint8_t, 4> rgba_from_bgra{2U, 1U, 0U, 3U};

constexpr auto mirrors = [](const auto& rows) static { return std::ranges::all_of(rows, [](const auto& row) static { return std::to_underlying(row.encoded) == std::to_underlying(row.decoded); }); };

static_assert(mirrors(std::array{
    values::Row{.encoded = rasm_rhino_overlay_features_flags_points, .decoded = ROF_POINTS},
    values::Row{.encoded = rasm_rhino_overlay_features_flags_lights, .decoded = ROF_LIGHTS},
    values::Row{.encoded = rasm_rhino_overlay_features_flags_mesh_wires, .decoded = ROF_MESHWIRES},
    values::Row{.encoded = rasm_rhino_overlay_features_flags_isocurves, .decoded = ROF_ISOS},
    values::Row{.encoded = rasm_rhino_overlay_features_flags_edges, .decoded = ROF_EDGES},
    values::Row{.encoded = rasm_rhino_overlay_features_flags_text, .decoded = ROF_TEXT},
    values::Row{.encoded = rasm_rhino_overlay_features_flags_curves, .decoded = ROF_CURVES},
    values::Row{.encoded = rasm_rhino_overlay_features_flags_annotations, .decoded = ROF_ANNOTATIONS},
    values::Row{.encoded = rasm_rhino_overlay_features_flags_subd_wires, .decoded = ROF_SUBDWIRES},
    values::Row{.encoded = rasm_rhino_overlay_features_flags_section_fill, .decoded = ROF_SECTION_FILL},
    values::Row{.encoded = rasm_rhino_overlay_features_flags_section_boundary, .decoded = ROF_SECTION_BOUNDARY}
}));

static_assert(mirrors(std::array{
    values::Row{.encoded = rasm_rhino_effect_histogram_flags_none, .decoded = IRhRdkPostEffectPipeline::eHistogram_None},
    values::Row{.encoded = rasm_rhino_effect_histogram_flags_before_early, .decoded = IRhRdkPostEffectPipeline::eHistogram_BeforeEarlyEffects},
    values::Row{.encoded = rasm_rhino_effect_histogram_flags_before_tone_mapping, .decoded = IRhRdkPostEffectPipeline::eHistogram_BeforeToneMapping},
    values::Row{.encoded = rasm_rhino_effect_histogram_flags_after_tone_mapping, .decoded = IRhRdkPostEffectPipeline::eHistogram_AfterToneMapping},
    values::Row{.encoded = rasm_rhino_effect_histogram_flags_after_late, .decoded = IRhRdkPostEffectPipeline::eHistogram_AfterLateEffects}
}));

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WINDOWS]

auto window_of(rasm_rhino_uuid session) -> std::expected<std::reference_wrapper<IRhRdkRenderWindow>, values::Rhino_error> {
    return values::present(RhRdkFindRenderWindow(std::bit_cast<ON_UUID>(session)), values::Rhino_error::missing);
}

// --- [VIEWS]

auto view_of(const rasm_rhino_render_view& given) -> std::expected<ON_3dmView, values::Rhino_error> {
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
auto write_file(const IRhRdkRenderWindow& window, const rasm_rhino_text& filename, const auto&... settings) -> std::expected<rasm_rhino_render_file_result, values::Rhino_error> {
    return values::wide_text(filename).and_then([&](const ON_wString& path) {
        const std::wstring_view named{path.Array(), path.UnsignedLength()};
        return values::require(!named.empty() && !named.contains(L'\0'), values::Rhino_error::invalid).and_then([&] {
            const auto written = file_results.encode(std::invoke(Write, window, path.Array(), settings...));
            return values::require(written.has_value(), values::Rhino_error::unsupported).transform([&] { return *written; });
        });
    });
}

// --- [CHANNELS]

auto pixel_order(const ON_UUID& channel) -> ComponentOrder {
    return channel == IRhRdkRenderWindow::chanRGBA                                                                                                  ? ComponentOrder::RGBA
           : channel == IRhRdkRenderWindow::chanRGB || channel == IRhRdkRenderWindow::chanAlbedoRGB || channel == IRhRdkRenderWindow::chanNormalXYZ ? ComponentOrder::RGB
                                                                                                                                                    : ComponentOrder::Irrelevant;
}

auto layout(const rasm_rhino_pixels& block, ON_2iSize extent, unsigned int pixel_size) -> std::expected<int, values::Rhino_error> {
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

auto exchange(IRhRdkRenderWindow::IChannelEx& channel, const rasm_rhino_region& region, int stride, std::same_as<std::span<const std::uint8_t>> auto pixels) -> bool {
    return channel.SetValueRect(region.x, region.y, region.width, region.height, stride, pixel_order(channel.Id()), pixels.data());
}

auto exchange(const IRhRdkRenderWindow::IChannelEx& channel, const rasm_rhino_region& region, int stride, std::span<std::uint8_t> pixels) -> bool {
    return channel.GetValueRect(region.x, region.y, region.width, region.height, stride, pixel_order(channel.Id()), pixels.data());
}

auto transfer_pixels(values::One_of<IRhRdkRenderWindow::IChannelEx, const IRhRdkRenderWindow::IChannelEx> auto& channel, const rasm_rhino_pixels& block, auto pixels)
    -> std::expected<void, values::Rhino_error> {
    return layout(block, {channel.Width(), channel.Height()}, channel.PixelSize()).and_then([&](int stride) {
        return values::require(exchange(channel, block.region, stride, pixels), values::Rhino_error::declined);
    });
}

auto transfer_pixels(const IRhRdkRenderWindow::IChannel& channel, const rasm_rhino_pixels& block, std::span<std::uint8_t> pixels) -> std::expected<void, values::Rhino_error> {
    return values::present(dynamic_cast<const IRhRdkRenderWindow::IChannelEx*>(&channel), values::Rhino_error::mismatched).and_then([&](const IRhRdkRenderWindow::IChannelEx& held) {
        return transfer_pixels(held, block, pixels);
    });
}

auto transfer_pixels(const IRhRdkPostEffectPipeline::IChannel& channel, const rasm_rhino_pixels& block, std::span<std::uint8_t> pixels) -> std::expected<void, values::Rhino_error> {
    return values::present(channel.CPU(), values::Rhino_error::unsupported).and_then([&](const IRhRdkRenderWindow::IChannelEx& cpu) { return transfer_pixels(cpu, block, pixels); });
}

auto transfer_pixels(IRhRdkRenderWindow::IChannel& channel, const rasm_rhino_pixels& block, std::span<const std::uint8_t> pixels) -> std::expected<void, values::Rhino_error> {
    return values::present(dynamic_cast<IRhRdkRenderWindow::IChannelEx*>(&channel), values::Rhino_error::mismatched).and_then([&](IRhRdkRenderWindow::IChannelEx& held) {
        return transfer_pixels(held, block, pixels);
    });
}

auto transfer_pixels(IRhRdkPostEffectPipeline::IChannel& channel, const rasm_rhino_pixels& block, std::span<const std::uint8_t> pixels) -> std::expected<void, values::Rhino_error> {
    return values::present(channel.CPU(), values::Rhino_error::unsupported).and_then([&](IRhRdkRenderWindow::IChannelEx& cpu) { return transfer_pixels(cpu, block, pixels); }).transform([&channel] {
        channel.Commit();
    });
}

auto use_channel(IRhRdkRenderWindow& window, const ON_UUID& id, auto operate) -> std::expected<void, values::Rhino_error> {
    const auto held = std::unique_ptr<IRhRdkRenderWindow::IChannel, decltype([](IRhRdkRenderWindow::IChannel* opened) static { opened->Close(); })>{window.OpenChannel(id)};
    return values::present(dynamic_cast<IRhRdkRenderWindow::IChannelEx*>(held.get()), values::Rhino_error::missing).and_then(std::move(operate));
}

auto transfer_pixels(IRhRdkRenderWindow& window, const rasm_rhino_pixels& block, auto pixels, const ON_UUID& id) -> std::expected<void, values::Rhino_error> {
    return use_channel(window, id, [&](IRhRdkRenderWindow::IChannelEx& held) { return transfer_pixels(held, block, pixels); });
}

template <typename Byte>
auto transfer_channel(const rasm_rhino_channel_source& from, const rasm_rhino_pixels& block) -> std::expected<void, values::Rhino_error> {
    return values::elements_of(static_cast<Byte*>(block.data), block.length).and_then([&](std::span<Byte> bytes) {
        const auto lent = [&]<typename Source>(std::type_identity<Source>, const auto&... context) {
            return values::present(static_cast<std::conditional_t<std::is_const_v<Byte>, Source, const Source>*>(from.source), values::Rhino_error::invalid).and_then([&](auto held) {
                return transfer_pixels(held.get(), block, bytes, context...);
            });
        };
        return values::visit_enumerator(from.kind,
            values::Overloaded{
                [&](magic_enum::enum_constant<rasm_rhino_channel_source_kind_window>) {
                    return window_of(from.session).and_then([&](IRhRdkRenderWindow& held) { return transfer_pixels(held, block, bytes, std::bit_cast<ON_UUID>(from.channel)); });
                },
                [&](magic_enum::enum_constant<rasm_rhino_channel_source_kind_channel>) { return lent(std::type_identity<IRhRdkRenderWindow::IChannel>{}); },
                [&](magic_enum::enum_constant<rasm_rhino_channel_source_kind_effect>) { return lent(std::type_identity<IRhRdkPostEffectPipeline::IChannel>{}); }
            });
    });
}

// --- [EFFECTS]

auto run_effects(IRhRdkRenderWindow& window, const rasm_rhino_effect_run& spec, const rasm_rhino_pixels& output) -> std::expected<void, values::Rhino_error> {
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

auto copy_overlay(const rasm_rhino_pixels& from, const rasm_rhino_pixels& into, std::invocable<const vImage_Buffer&, const vImage_Buffer&> auto convert) -> std::expected<void, values::Rhino_error> {
    return values::build_from(
        [&](auto sources, auto targets) {
            return values::each(std::views::zip(sources, targets), [&](const auto& rows) {
                const auto& [source, target] = rows;
                const vImage_Buffer read{.data = source.data(), .height = 1U, .width = static_cast<vImagePixelCount>(from.region.width), .rowBytes = source.size()};
                const vImage_Buffer written{.data = target.data(), .height = 1U, .width = read.width, .rowBytes = target.size()};
                return values::require(std::invoke(convert, read, written) == kvImageNoError, values::Rhino_error::failed);
            });
        },
        values::rows_of(from),
        values::rows_of(into));
}

auto overlay(const rasm_rhino_render_overlay& spec, const rasm_rhino_pixels& output) -> std::expected<void, values::Rhino_error> {
    const auto [left, top, width, height] = output.region;
    return values::build_from(
        [&](const ON_3dmView& view, const CRhinoDoc& doc, const CDisplayPipelineAttributes& attributes, rasm_rhino_overlay_format selected, rasm_rhino_overlay_features_flags mask) {
            const bool coverage = selected == rasm_rhino_overlay_format_coverage;
            const auto flags = std::to_underlying(mask);
            const auto read = coverage ? &CRhinoRenderOverlays::GetOverlayAsAlpha : &CRhinoRenderOverlays::GetOverlay;
            const auto colored = +[](const vImage_Buffer& image, const vImage_Buffer& block) static { return vImagePermuteChannels_ARGB8888(&image, &block, rgba_from_bgra.data(), kvImageDoNotTile); };
            const auto covered = +[](const vImage_Buffer& image, const vImage_Buffer& block) static { return vImageExtractChannel_ARGB8888(&image, &block, rgba_from_bgra.front(), kvImageDoNotTile); };
            const auto shown = [&](CRhinoDib& image, auto convert) { return values::pixels_of(image).and_then([&](const rasm_rhino_pixels& from) { return copy_overlay(from, output, convert); }); };
            CRhinoRenderOverlays overlays{doc};
            CRhinoDib dib;
            const auto combined = [&] {
                CRhinoDib image{width, height, 32};
                return values::pixels_of(image)
                    .and_then([&](const rasm_rhino_pixels& under) { return copy_overlay(output, under, colored); })
                    .and_then([&] { return values::require(overlays.CombineOverlays(dib, image), values::Rhino_error::declined); })
                    .and_then([&] { return shown(image, colored); });
            };
            return values::all(values::require(!spec.combines || !coverage, values::Rhino_error::invalid),
                values::require(output.pixel_size == (coverage ? 1U : 4U), values::Rhino_error::mismatched),
                values::require(left == 0 && top == 0 && width > 0 && height > 0, values::Rhino_error::out_of_range))
                .and_then([&] { return values::require(overlays.CreateOverlays(view, attributes, width, height, flags, true) && (overlays.*read)(dib, flags), values::Rhino_error::declined); })
                .and_then([&] { return values::require(dib.Width() == width && dib.Height() == height, values::Rhino_error::mismatched); })
                .and_then([&] { return spec.combines ? combined() : shown(dib, coverage ? covered : colored); });
        },
        view_of(spec.view),
        values::document_of(spec.document),
        values::present(CRhinoDisplayAttrsMgr::FindDisplayAttrsDesc(std::bit_cast<ON_UUID>(spec.mode)), values::Rhino_error::missing).and_then([](const DisplayAttrsMgrListDesc& mode) static {
            return values::present(mode.m_pAttrs, values::Rhino_error::missing);
        }),
        values::enumerator_of(spec.format),
        values::flag_set_of(spec.features));
}

// --- [SESSIONS]

auto renderer_of(const ON_UUID& id) -> std::expected<std::reference_wrapper<CRhinoRenderPlugIn>, values::Rhino_error> {
    return ON_UuidIsNil(id) ? values::present(RhinoApp().CurrentRenderPlugIn(), values::Rhino_error::missing)
                            : values::present(CRhinoPlugIn::GetLoadedPlugIn(id), values::Rhino_error::missing).and_then([](const CRhinoPlugInRecord& record) static {
                                  return values::present(CRhinoRenderPlugIn::Cast(record.PlugIn()), values::Rhino_error::missing);
                              });
}

auto start(CRhinoRenderPlugIn& renderer, CRhinoDoc& doc, rasm_rhino_render_region_output output, const rasm_rhino_render_request& asked) -> std::expected<CRhinoCommand::result, values::Rhino_error> {
    const auto [left, top, width, height] = asked.area;
    CRhinoCommandContext context{doc};
    context.m_style = asked.scripted ? CRhinoCommandContext::script_ui : CRhinoCommandContext::interactive_ui;
    return asked.view == 0U ? values::require(left == 0 && top == 0 && width == 0 && height == 0 && output == rasm_rhino_render_region_output_window, values::Rhino_error::unsupported).transform([&] {
        return renderer.Render(context, asked.preview);
    })
                            : values::view_of(asked.view).and_then([&](CRhinoView& view) {
                                  const auto port = view.ActiveViewport().VP().ScreenPortSize();
                                  RECT rectangle{.left = left, .top = top, .right = long{left} + width, .bottom = long{top} + height};
                                  return values::all(values::require(view.DocumentRuntimeSerialNumber() == context.m_rhino_doc_sn, values::Rhino_error::mismatched),
                                      values::require(left >= 0 && top >= 0 && width >= region_minimum && height >= region_minimum && width <= port.cx - left && height <= port.cy - top,
                                          values::Rhino_error::out_of_range))
                                      .transform([&] {
                                          return renderer.RenderWindow(
                                              context, asked.preview, &view, &rectangle, output == rasm_rhino_render_region_output_viewport, output == rasm_rhino_render_region_output_enlarged);
                                      });
                              });
}

auto session_of(const ON_UUID& id) -> std::expected<std::reference_wrapper<IRhRdkRenderSession>, values::Rhino_error> {
    return values::require_main_thread().and_then([&] { return values::present(RhRdkFindRenderSession(id), values::Rhino_error::missing); });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [WINDOWS]

extern "C" rasm_rhino_status rasm_rhino_render_window_create(uint32_t document, const rasm_rhino_render_view* view, int32_t width, int32_t height, rasm_rhino_uuid* session) noexcept {
    return values::boundary(
        values::borrowed(session),
        [=](const rasm_rhino_render_view& given) {
            return values::require(width > 0 && height > 0, values::Rhino_error::out_of_range).and_then([&] {
                return values::build_from(
                    [&](const CRhinoDoc& doc, const ON_3dmView& camera) {
                        return values::present(RhRdkNewRenderSession(doc, ON_nil_uuid), values::Rhino_error::declined).and_then([&](IRhRdkRenderSession& opened) {
                            IRhRdkRenderWindow& window = opened.RenderWindow();
                            window.SetView(camera);
                            return values::require(window.SetSize(ON_2iSize{width, height}), values::Rhino_error::declined)
                                .transform([&opened] { return std::bit_cast<rasm_rhino_uuid>(opened.RenderSessionId()); })
                                .or_else([&opened](values::Rhino_error reason) -> std::expected<rasm_rhino_uuid, values::Rhino_error> {
                                    opened.Dispose();
                                    return std::unexpected{reason};
                                });
                        });
                    },
                    values::document_of(document),
                    view_of(given));
            });
        },
        values::borrowed(view));
}

extern "C" void rasm_rhino_render_window_destroy(rasm_rhino_uuid session) noexcept {
    values::contain([session] { std::ranges::for_each(values::borrowed(RhRdkFindRenderSession(std::bit_cast<ON_UUID>(session))), [](IRhRdkRenderSession& held) static { held.Dispose(); }); });
}

extern "C" rasm_rhino_status rasm_rhino_render_window_channel_add(rasm_rhino_uuid session, rasm_rhino_uuid channel, uint32_t pixel_size) noexcept {
    return values::boundary([=] {
        const auto id = std::bit_cast<ON_UUID>(channel);
        return values::require(pixel_size != 0U && !ON_UuidIsNil(id), values::Rhino_error::invalid).and_then([&] { return window_of(session); }).and_then([&](IRhRdkRenderWindow& target) {
            const auto placed = target.IsChannelAvailable(id)
                                    ? use_channel(target, id, [&](const IRhRdkRenderWindow::IChannelEx& held) { return values::require(held.PixelSize() == pixel_size, values::Rhino_error::mismatched); })
                                    : values::require(target.AddChannel(id, pixel_size), values::Rhino_error::declined);
            return placed.and_then([&] { return values::require(target.PreAllocateChannel(id), values::Rhino_error::declined); });
        });
    });
}

extern "C" rasm_rhino_status rasm_rhino_render_window_channel_show(rasm_rhino_uuid session, rasm_rhino_uuid channel) noexcept {
    return values::boundary([=] {
        return window_of(session).and_then([id = std::bit_cast<ON_UUID>(channel)](IRhRdkRenderWindow& target) { return values::require(target.ShowChannel(id), values::Rhino_error::declined); });
    });
}

extern "C" rasm_rhino_status rasm_rhino_render_window_save(rasm_rhino_uuid session, rasm_rhino_text filename, rasm_rhino_uuid renderer, bool saves_alpha, rasm_rhino_render_file_result* result) noexcept {
    return values::boundary(values::borrowed(result), [&] {
        return window_of(session).and_then([&](const IRhRdkRenderWindow& target) {
            return write_file<&IRhRdkRenderWindow::SaveRenderImageAs>(target, filename, std::bit_cast<ON_UUID>(renderer), saves_alpha);
        });
    });
}

extern "C" rasm_rhino_status rasm_rhino_render_frame_write(rasm_rhino_uuid session, rasm_rhino_text filename, rasm_rhino_render_file_result* result) noexcept {
    return values::boundary(values::borrowed(result), [&] {
        return window_of(session).and_then([&](const IRhRdkRenderWindow& target) { return write_file<&IRhRdkRenderWindow::WriteFrameBufferFile>(target, filename); });
    });
}

// --- [CHANNELS]

extern "C" rasm_rhino_status rasm_rhino_channel_read(const rasm_rhino_channel_source* source, const rasm_rhino_pixels* pixels) noexcept {
    return values::boundary(transfer_channel<std::uint8_t>, values::borrowed(source), values::borrowed(pixels));
}

extern "C" rasm_rhino_status rasm_rhino_channel_write(const rasm_rhino_channel_source* source, const rasm_rhino_pixels* pixels) noexcept {
    return values::boundary(transfer_channel<const std::uint8_t>, values::borrowed(source), values::borrowed(pixels));
}

// --- [EFFECTS]

extern "C" rasm_rhino_status rasm_rhino_render_effects_run(rasm_rhino_uuid session, const rasm_rhino_effect_run* run, const rasm_rhino_pixels* pixels) noexcept {
    return values::boundary(
        [session](const rasm_rhino_effect_run& spec, const rasm_rhino_pixels& output) {
            return window_of(session).and_then([&](IRhRdkRenderWindow& window) { return run_effects(window, spec, output); });
        },
        values::borrowed(run),
        values::borrowed(pixels));
}

extern "C" rasm_rhino_status rasm_rhino_post_effect_report(void* pipeline, int32_t rows, bool* proceed) noexcept {
    return values::boundary(
        values::borrowed(proceed),
        [rows](IRhRdkPostEffectPipeline& running) { return values::require(rows >= 0, values::Rhino_error::out_of_range).transform([&] { return running.ReportProgress(rows); }); },
        values::borrowed(static_cast<IRhRdkPostEffectPipeline*>(pipeline)));
}

// --- [OVERLAYS]

extern "C" rasm_rhino_status rasm_rhino_render_overlay_read(const rasm_rhino_render_overlay* overlay, const rasm_rhino_pixels* pixels) noexcept {
    return values::boundary(render::overlay, values::borrowed(overlay), values::borrowed(pixels));
}

// --- [STARTS]

extern "C" rasm_rhino_status rasm_rhino_render_start(uint32_t document, const rasm_rhino_render_request* request, uint32_t* command_result) noexcept {
    return values::boundary(
        values::borrowed(command_result),
        [document](const rasm_rhino_render_request& asked) {
            return values::require_main_thread()
                .and_then([&] {
                    return values::build_from(
                        std::bind_back(start, std::cref(asked)), renderer_of(std::bit_cast<ON_UUID>(asked.renderer)), values::document_of(document), values::enumerator_of(asked.output));
                })
                .transform([](CRhinoCommand::result ended) static { return static_cast<std::uint32_t>(ended); });
        },
        values::borrowed(request));
}

// --- [SESSIONS]

extern "C" rasm_rhino_status rasm_rhino_render_session_read(const rasm_rhino_render_session_request* request, rasm_rhino_render_session* session) noexcept {
    return values::boundary(
        values::borrowed(session),
        [](const rasm_rhino_render_session_request& asked) static {
            const auto id = std::bit_cast<ON_UUID>(asked.id);
            return session_orders.decode(asked.order)
                .and_then([&](auto order) {
                    const auto flags = static_cast<unsigned int>(order)
                                       | (asked.quiescent ? static_cast<unsigned int>(frs_quiescent_ok) : 0U)
                                       | (asked.initializing ? static_cast<unsigned int>(frs_initializing_ok) : 0U);
                    return values::present(asked.by_renderer ? RhRdkFindRenderSession(id, flags) : RhRdkFindRenderSession(id), values::Rhino_error::missing);
                })
                .and_then([](const IRhRdkRenderSession& held) static {
                    const auto status = session_statuses.encode(held.GetStatus());
                    return values::require(status.has_value(), values::Rhino_error::unsupported).transform([&] {
                        return rasm_rhino_render_session{
                            .id = std::bit_cast<rasm_rhino_uuid>(held.RenderSessionId()),
                            .renderer = std::bit_cast<rasm_rhino_uuid>(held.RenderEngineId()),
                            .document = held.RhinoDocSerialNumber(),
                            .status = *status,
                            .elapsed_seconds = held.ElapsedSeconds(),
                            .valuable = held.IsLastRenderingValuable(),
                            .canceled = held.WasCanceled(),
                            .reserved = {}
                        };
                    });
                });
        },
        values::borrowed(request));
}

extern "C" rasm_rhino_status rasm_rhino_render_session_stop(rasm_rhino_uuid id) noexcept {
    return values::boundary([session = std::bit_cast<ON_UUID>(id)] { return session_of(session).transform([](IRhRdkRenderSession& held) static { held.StopRendering(); }); });
}

extern "C" rasm_rhino_status rasm_rhino_render_session_close(rasm_rhino_uuid id) noexcept {
    return values::boundary([session = std::bit_cast<ON_UUID>(id)] {
        return session_of(session).and_then([](const IRhRdkRenderSession& held) static { return renderer_of(held.RenderEngineId()); }).and_then([](CRhinoRenderPlugIn& renderer) static {
            return values::require(renderer.CloseRenderWindow() != 0, values::Rhino_error::declined);
        });
    });
}

}
