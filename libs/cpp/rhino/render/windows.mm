#include <Accelerate/Accelerate.h>
#include <RhinoSdkRenderOverlays.h>

#include <algorithm>
#include <array>
#include <bit>
#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/render/render.h"

namespace rasm::rhino::render {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto effect_contexts = Correspondence{
    Row{.encoded = rasm_rhino_effect_context_production, .decoded = IRhRdkPostEffectPipeline::ExecuteContexts::ProductionRendering},
    Row{.encoded = rasm_rhino_effect_context_realtime, .decoded = IRhRdkPostEffectPipeline::ExecuteContexts::RealtimeRendering},
    Row{.encoded = rasm_rhino_effect_context_viewport, .decoded = IRhRdkPostEffectPipeline::ExecuteContexts::ViewportDisplay},
    Row{.encoded = rasm_rhino_effect_context_thumbnail, .decoded = IRhRdkPostEffectPipeline::ExecuteContexts::ThumbnailCreation},
    Row{.encoded = rasm_rhino_effect_context_hdr, .decoded = IRhRdkPostEffectPipeline::ExecuteContexts::ConvertingToHDR},
};

constexpr std::array effect_stages{
    Row{.encoded = rasm_rhino_render_stage_early, .decoded = IRhRdkPostEffectPipeline::CreationFlags_DisableEarlyPostEffects},
    Row{.encoded = rasm_rhino_render_stage_tone_mapping, .decoded = IRhRdkPostEffectPipeline::CreationFlags_DisableToneMappingPostEffects},
    Row{.encoded = rasm_rhino_render_stage_late, .decoded = IRhRdkPostEffectPipeline::CreationFlags_DisableLatePostEffects},
    Row{.encoded = rasm_rhino_render_stage_gamma, .decoded = IRhRdkPostEffectPipeline::CreationFlags_DisableGamma},
};

constexpr auto file_results = Correspondence{
    Row{.encoded = rasm_rhino_render_file_result_success, .decoded = IRhRdkRenderWindow::FileResult::Success},
    Row{.encoded = rasm_rhino_render_file_result_open_read_fail, .decoded = IRhRdkRenderWindow::FileResult::OpenReadFail},
    Row{.encoded = rasm_rhino_render_file_result_open_write_fail, .decoded = IRhRdkRenderWindow::FileResult::OpenWriteFail},
    Row{.encoded = rasm_rhino_render_file_result_read_fail, .decoded = IRhRdkRenderWindow::FileResult::ReadFail},
    Row{.encoded = rasm_rhino_render_file_result_write_fail, .decoded = IRhRdkRenderWindow::FileResult::WriteFail},
    Row{.encoded = rasm_rhino_render_file_result_read_exception, .decoded = IRhRdkRenderWindow::FileResult::ReadException},
    Row{.encoded = rasm_rhino_render_file_result_write_exception, .decoded = IRhRdkRenderWindow::FileResult::WriteException},
    Row{.encoded = rasm_rhino_render_file_result_wrong_renderer, .decoded = IRhRdkRenderWindow::FileResult::WrongRenderer},
};

static_assert(std::to_underlying(rasm_rhino_effect_histogram_none) == std::to_underlying(IRhRdkPostEffectPipeline::eHistogram_None));
static_assert(std::to_underlying(rasm_rhino_effect_histogram_before_early) == std::to_underlying(IRhRdkPostEffectPipeline::eHistogram_BeforeEarlyEffects));
static_assert(std::to_underlying(rasm_rhino_effect_histogram_before_tone_mapping) == std::to_underlying(IRhRdkPostEffectPipeline::eHistogram_BeforeToneMapping));
static_assert(std::to_underlying(rasm_rhino_effect_histogram_after_tone_mapping) == std::to_underlying(IRhRdkPostEffectPipeline::eHistogram_AfterToneMapping));
static_assert(std::to_underlying(rasm_rhino_effect_histogram_after_late) == std::to_underlying(IRhRdkPostEffectPipeline::eHistogram_AfterLateEffects));

static_assert(std::to_underlying(rasm_rhino_overlay_feature_points) == std::to_underlying(ROF_POINTS));
static_assert(std::to_underlying(rasm_rhino_overlay_feature_lights) == std::to_underlying(ROF_LIGHTS));
static_assert(std::to_underlying(rasm_rhino_overlay_feature_mesh_wires) == std::to_underlying(ROF_MESHWIRES));
static_assert(std::to_underlying(rasm_rhino_overlay_feature_isocurves) == std::to_underlying(ROF_ISOS));
static_assert(std::to_underlying(rasm_rhino_overlay_feature_edges) == std::to_underlying(ROF_EDGES));
static_assert(std::to_underlying(rasm_rhino_overlay_feature_text) == std::to_underlying(ROF_TEXT));
static_assert(std::to_underlying(rasm_rhino_overlay_feature_curves) == std::to_underlying(ROF_CURVES));
static_assert(std::to_underlying(rasm_rhino_overlay_feature_annotations) == std::to_underlying(ROF_ANNOTATIONS));
static_assert(std::to_underlying(rasm_rhino_overlay_feature_subd_wires) == std::to_underlying(ROF_SUBDWIRES));
static_assert(std::to_underlying(rasm_rhino_overlay_feature_section_fill) == std::to_underlying(ROF_SECTION_FILL));
static_assert(std::to_underlying(rasm_rhino_overlay_feature_section_boundary) == std::to_underlying(ROF_SECTION_BOUNDARY));

// --- [OPERATIONS] ----------------------------------------------------------------------

auto pixel_order(const ON_UUID& channel) -> ComponentOrder {
    return channel == IRhRdkRenderWindow::chanRGBA                                                                                                  ? ComponentOrder::RGBA
           : channel == IRhRdkRenderWindow::chanRGB || channel == IRhRdkRenderWindow::chanAlbedoRGB || channel == IRhRdkRenderWindow::chanNormalXYZ ? ComponentOrder::RGB
                                                                                                                                                    : ComponentOrder::Irrelevant;
}

auto layout(const rasm_rhino_pixel_buffer& buffer, ON_2iSize extent, unsigned int pixel_size) -> std::expected<int, Refusal> {
    const auto [left, top, width, height] = buffer.region;
    return all(require(buffer.pixel_size == pixel_size && pixel_size != 0U, Refusal::mismatched),
        require(left >= 0 && top >= 0 && width > 0 && height > 0 && left <= extent.cx && top <= extent.cy && width <= extent.cx - left && height <= extent.cy - top, Refusal::out_of_range))
        .and_then([&] {
            const auto row = static_cast<std::size_t>(width) * pixel_size;
            const auto available = buffer.count >= row;
            return require(
                available && std::in_range<int>(buffer.stride) && buffer.stride >= row && static_cast<std::size_t>(height - 1) <= (buffer.count - row) / buffer.stride, Refusal::out_of_range)
                .transform([&] { return static_cast<int>(buffer.stride); });
        });
}

auto exchange(IRhRdkRenderWindow::IChannelEx& channel, const rasm_rhino_pixel_region& region, int stride, std::same_as<std::span<const std::uint8_t>> auto pixels) -> bool {
    return channel.SetValueRect(region.x, region.y, region.width, region.height, stride, pixel_order(channel.Id()), pixels.data());
}

auto exchange(const IRhRdkRenderWindow::IChannelEx& channel, const rasm_rhino_pixel_region& region, int stride, std::span<std::uint8_t> pixels) -> bool {
    return channel.GetValueRect(region.x, region.y, region.width, region.height, stride, pixel_order(channel.Id()), pixels.data());
}

auto transfer_pixels(auto& channel, const rasm_rhino_pixel_buffer& buffer, auto pixels) -> std::expected<void, Refusal> {
    return layout(buffer, {channel.Width(), channel.Height()}, channel.PixelSize()).and_then([&](int stride) { return require(exchange(channel, buffer.region, stride, pixels), Refusal::declined); });
}

auto transfer_pixels(const IRhRdkRenderWindow::IChannel& channel, const rasm_rhino_pixel_buffer& buffer, std::span<std::uint8_t> pixels) -> std::expected<void, Refusal> {
    return present(dynamic_cast<const IRhRdkRenderWindow::IChannelEx*>(&channel), Refusal::mismatched).and_then([&](const IRhRdkRenderWindow::IChannelEx& held) {
        return transfer_pixels(held, buffer, pixels);
    });
}

auto transfer_pixels(const IRhRdkPostEffectPipeline::IChannel& channel, const rasm_rhino_pixel_buffer& buffer, std::span<std::uint8_t> pixels) -> std::expected<void, Refusal> {
    return present(channel.CPU(), Refusal::unsupported).and_then([&](const IRhRdkRenderWindow::IChannelEx& cpu) { return transfer_pixels(cpu, buffer, pixels); });
}

auto use_channel(IRhRdkRenderWindow& window, const ON_UUID& id, auto operate) -> std::expected<void, Refusal> {
    const auto held = std::unique_ptr<IRhRdkRenderWindow::IChannel, decltype([](IRhRdkRenderWindow::IChannel* opened) static { opened->Close(); })>{window.OpenChannel(id)};
    return present(dynamic_cast<IRhRdkRenderWindow::IChannelEx*>(held.get()), Refusal::missing).and_then(std::move(operate));
}

auto transfer_pixels(IRhRdkRenderWindow& window, const rasm_rhino_pixel_buffer& buffer, auto pixels, const ON_UUID& id) -> std::expected<void, Refusal> {
    return use_channel(window, id, [&](IRhRdkRenderWindow::IChannelEx& held) { return transfer_pixels(held, buffer, pixels); });
}

auto transfer_channel(auto channel, std::optional<const rasm_rhino_pixel_buffer&> buffer, auto bytes_of, const auto... context) noexcept -> rasm_rhino_status {
    return boundary([&](auto& target, const rasm_rhino_pixel_buffer& spec) { return bytes_of(spec.count).and_then([&](auto bytes) { return transfer_pixels(target, spec, bytes, context...); }); },
        channel,
        buffer);
}

auto copy_overlay(CRhinoDib& dib, std::span<std::uint8_t> pixels, std::size_t stride, bool coverage) -> std::expected<void, Refusal> {
    constexpr std::array<std::uint8_t, 4> rgba_from_bgra{2U, 1U, 0U, 3U};
    return pixel_rows(dib).and_then([&](auto rows) {
        return require(std::ranges::all_of(std::views::zip(std::views::iota(0UZ), rows),
                           [&](const auto& entry) {
                               const auto [row, source] = entry;
                               const vImage_Buffer read{.data = source.data(), .height = 1U, .width = source.size() / rgba_from_bgra.size(), .rowBytes = source.size()};
                               const vImage_Buffer written{.data = pixels.subspan(row * stride).data(), .height = 1U, .width = read.width, .rowBytes = stride};
                               return (coverage ? vImageExtractChannel_ARGB8888(&read, &written, rgba_from_bgra.front(), kvImageDoNotTile)
                                                : vImagePermuteChannels_ARGB8888(&read, &written, rgba_from_bgra.data(), kvImageDoNotTile))
                                      == kvImageNoError;
                           }),
            Refusal::failed);
    });
}

auto overlay(const CRhinoDoc& doc,
    const ON_3dmView& view,
    const CDisplayPipelineAttributes& attributes,
    rasm_rhino_overlay_feature features,
    rasm_rhino_overlay_format format,
    const rasm_rhino_pixel_buffer& buffer,
    std::span<std::uint8_t> pixels) -> std::expected<void, Refusal> {
    const auto [_, _, width, height] = buffer.region;
    return build_from(
        [&](rasm_rhino_overlay_format selected, rasm_rhino_overlay_feature mask) {
            const bool coverage = selected == rasm_rhino_overlay_format_coverage;
            return layout(buffer, {width, height}, coverage ? 1U : 4U).and_then([&](int stride) {
                CRhinoRenderOverlays overlays{doc};
                CRhinoDib dib;
                const auto flags = std::to_underlying(mask);
                const auto read = coverage ? &CRhinoRenderOverlays::GetOverlayAsAlpha : &CRhinoRenderOverlays::GetOverlay;
                return require(overlays.CreateOverlays(view, attributes, width, height, flags, true) && (overlays.*read)(dib, flags), Refusal::declined)
                    .and_then([&] { return require(dib.Width() == width && dib.Height() == height, Refusal::mismatched); })
                    .and_then([&] { return copy_overlay(dib, pixels, static_cast<std::size_t>(stride), coverage); });
            });
        },
        enumerator_of(format),
        flag_set_of(features));
}

auto run_effects(IRhRdkRenderWindow& window, const rasm_rhino_effect_run& spec, const rasm_rhino_pixel_buffer& output, std::span<std::uint8_t> pixels) -> std::expected<void, Refusal> {
    return all(flag_set_of(spec.stages), flag_set_of(spec.histograms), layout(output, window.Size(), output.pixel_size))
        .and_then([&] { return effect_contexts.decode(spec.context); })
        .and_then([&](IRhRdkPostEffectPipeline::ExecuteContexts context) {
            const auto disabled = std::ranges::fold_left(
                effect_stages, 0U, [&](unsigned int flags, const auto& stage) { return (spec.stages & stage.encoded) == 0U ? flags | static_cast<unsigned int>(stage.decoded) : flags; });
            const auto showing = std::bit_cast<ON_UUID>(spec.showing_channel);
            const auto result = std::bit_cast<ON_UUID>(spec.output_channel);
            const auto [left, top, width, height] = output.region;
            const auto region = ON_4iRect{left, top, left + width, top + height};
            const auto histograms = static_cast<IRhRdkPostEffectPipeline::Histograms>(spec.histograms);
            const std::unique_ptr<IRhRdkPostEffectPipeline> pipeline{IRhRdkPostEffectPipeline::New(window, showing, static_cast<int>(disabled))};
            return present(pipeline.get(), Refusal::missing)
                .and_then([&](IRhRdkPostEffectPipeline& held) { return require(held.Execute(region, spec.rendering, context, histograms), Refusal::declined); })
                .and_then([&] { return present(pipeline->GetChannelForRead(result, 0U), Refusal::missing); })
                .and_then([&](const IRhRdkPostEffectPipeline::IChannel& read) { return transfer_pixels(read, output, pixels); });
        });
}

}

// --- [WINDOWS] -------------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_render_window_create(uint32_t document, const void* view, int32_t width, int32_t height, void* _Nullable* _Nonnull window) noexcept {
    return boundary(
        borrowed(window),
        [=](const ON_3dmView& camera) {
            return require(width > 0 && height > 0, Refusal::out_of_range).and_then([&] { return document_of(document); }).and_then([&](const CRhinoDoc& doc) {
                auto held = std::unique_ptr<IRhRdkRenderWindow>{IRhRdkRenderWindow::New(doc, camera)};
                return require(held != nullptr && held->SetSize(ON_2iSize{width, height}), Refusal::declined).transform([&] { return std::move(held); });
            });
        },
        borrowed(static_cast<const ON_3dmView*>(view)));
}

extern "C" void rasm_rhino_render_window_destroy(void* _Nullable window) noexcept {
    contain([window] { const auto held = std::unique_ptr<IRhRdkRenderWindow>{static_cast<IRhRdkRenderWindow*>(window)}; });
}

extern "C" rasm_rhino_status rasm_rhino_render_window_save(const void* window, const void* filename, rasm_rhino_uuid renderer, bool save_alpha, rasm_rhino_render_file_result* result) noexcept {
    return boundary(
        borrowed(result),
        [engine = std::bit_cast<ON_UUID>(renderer), save_alpha](const IRhRdkRenderWindow& target, const ON_wString& path) {
            const int length = path.Length();
            return require(length > 0 && length == ON_wString::Length(path.Array()), Refusal::invalid).and_then([&] {
                const auto saved = file_results.encode(target.SaveRenderImageAs(path.Array(), engine, save_alpha));
                return require(saved.has_value(), Refusal::unsupported).transform([&] { return *saved; });
            });
        },
        borrowed(static_cast<const IRhRdkRenderWindow*>(window)),
        borrowed(static_cast<const ON_wString*>(filename)));
}

// --- [CHANNELS] ------------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_render_window_channel_add(void* window, rasm_rhino_uuid channel, uint32_t pixel_size) noexcept {
    return boundary(
        [id = std::bit_cast<ON_UUID>(channel), pixel_size](IRhRdkRenderWindow& target) {
            return require(pixel_size != 0U && !ON_UuidIsNil(id), Refusal::invalid).and_then([&] {
                const auto placed = target.IsChannelAvailable(id)
                                        ? use_channel(target, id, [&](const IRhRdkRenderWindow::IChannelEx& held) { return require(held.PixelSize() == pixel_size, Refusal::mismatched); })
                                        : require(target.AddChannel(id, pixel_size), Refusal::declined);
                return placed.and_then([&] { return require(target.PreAllocateChannel(id), Refusal::declined); });
            });
        },
        borrowed(static_cast<IRhRdkRenderWindow*>(window)));
}

extern "C" rasm_rhino_status rasm_rhino_render_window_channel_read(void* window, rasm_rhino_uuid channel, const rasm_rhino_pixel_buffer* buffer, uint8_t* pixels) noexcept {
    return transfer_channel(borrowed(static_cast<IRhRdkRenderWindow*>(window)), borrowed(buffer), std::bind_front(elements_of<std::uint8_t>, pixels), std::bit_cast<ON_UUID>(channel));
}

extern "C" rasm_rhino_status rasm_rhino_render_window_channel_write(void* window, rasm_rhino_uuid channel, const rasm_rhino_pixel_buffer* buffer, const uint8_t* pixels) noexcept {
    return transfer_channel(borrowed(static_cast<IRhRdkRenderWindow*>(window)), borrowed(buffer), std::bind_front(elements_of<const std::uint8_t>, pixels), std::bit_cast<ON_UUID>(channel));
}

extern "C" rasm_rhino_status rasm_rhino_render_channel_read(const void* channel, const rasm_rhino_pixel_buffer* buffer, uint8_t* pixels) noexcept {
    return transfer_channel(borrowed(static_cast<const IRhRdkRenderWindow::IChannel*>(channel)), borrowed(buffer), std::bind_front(elements_of<std::uint8_t>, pixels));
}

// --- [EFFECTS] -------------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_post_effect_channel_read(const void* channel, const rasm_rhino_pixel_buffer* buffer, uint8_t* pixels) noexcept {
    return transfer_channel(borrowed(static_cast<const IRhRdkPostEffectPipeline::IChannel*>(channel)), borrowed(buffer), std::bind_front(elements_of<std::uint8_t>, pixels));
}

extern "C" rasm_rhino_status rasm_rhino_render_effects_run(void* window, const rasm_rhino_effect_run* run, const rasm_rhino_pixel_buffer* buffer, uint8_t* pixels) noexcept {
    return boundary(
        [pixels](IRhRdkRenderWindow& target, const rasm_rhino_effect_run& spec, const rasm_rhino_pixel_buffer& output) {
            return elements_of(pixels, output.count).and_then([&](std::span<std::uint8_t> bytes) { return run_effects(target, spec, output, bytes); });
        },
        borrowed(static_cast<IRhRdkRenderWindow*>(window)),
        borrowed(run),
        borrowed(buffer));
}

extern "C" rasm_rhino_status rasm_rhino_render_overlays_read(
    uint32_t document, const void* view, rasm_rhino_uuid mode, rasm_rhino_overlay_feature features, rasm_rhino_overlay_format format, const rasm_rhino_pixel_buffer* buffer, uint8_t* pixels) noexcept {
    return boundary(
        [=, mode_id = std::bit_cast<ON_UUID>(mode)](const ON_3dmView& camera, const rasm_rhino_pixel_buffer& output) {
            return build_from(
                [&](const CRhinoDoc& doc, const DisplayAttrsMgrListDesc& mode_desc, std::span<std::uint8_t> bytes) {
                    return present(mode_desc.m_pAttrs, Refusal::missing).and_then([&](const CDisplayPipelineAttributes& attrs) {
                        return overlay(doc, camera, attrs, features, format, output, bytes);
                    });
                },
                document_of(document),
                present(CRhinoDisplayAttrsMgr::FindDisplayAttrsDesc(mode_id), Refusal::missing),
                elements_of(pixels, output.count));
        },
        borrowed(static_cast<const ON_3dmView*>(view)),
        borrowed(buffer));
}

}
