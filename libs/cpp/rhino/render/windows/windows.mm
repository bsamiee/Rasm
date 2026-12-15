#include "rhino/render/windows/windows.h"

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
#include <span>
#include <string_view>
#include <type_traits>
#include <utility>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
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
    values::Row{.encoded = rasm_rhino_render_stage_early, .decoded = IRhRdkPostEffectPipeline::CreationFlags_DisableEarlyPostEffects},
    values::Row{.encoded = rasm_rhino_render_stage_tone_mapping, .decoded = IRhRdkPostEffectPipeline::CreationFlags_DisableToneMappingPostEffects},
    values::Row{.encoded = rasm_rhino_render_stage_late, .decoded = IRhRdkPostEffectPipeline::CreationFlags_DisableLatePostEffects},
    values::Row{.encoded = rasm_rhino_render_stage_gamma, .decoded = IRhRdkPostEffectPipeline::CreationFlags_DisableGamma}
};

static_assert(std::to_underlying(rasm_rhino_effect_histogram_none) == std::to_underlying(IRhRdkPostEffectPipeline::eHistogram_None));
static_assert(std::to_underlying(rasm_rhino_effect_histogram_before_early) == std::to_underlying(IRhRdkPostEffectPipeline::eHistogram_BeforeEarlyEffects));
static_assert(std::to_underlying(rasm_rhino_effect_histogram_before_tone_mapping) == std::to_underlying(IRhRdkPostEffectPipeline::eHistogram_BeforeToneMapping));
static_assert(std::to_underlying(rasm_rhino_effect_histogram_after_tone_mapping) == std::to_underlying(IRhRdkPostEffectPipeline::eHistogram_AfterToneMapping));
static_assert(std::to_underlying(rasm_rhino_effect_histogram_after_late) == std::to_underlying(IRhRdkPostEffectPipeline::eHistogram_AfterLateEffects));

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FILES]

auto file_written(const void* window, const rasm_rhino_text& filename, rasm_rhino_render_file_result* result, auto write) noexcept -> rasm_rhino_status {
    return values::boundary(
        values::borrowed(result),
        [&](const IRhRdkRenderWindow& target) {
            return values::wide_text(filename).and_then([&](const ON_wString& path) {
                const std::wstring_view named{path.Array(), path.UnsignedLength()};
                return values::require(!named.empty() && !named.contains(L'\0'), values::Rhino_error::invalid).and_then([&] {
                    const auto written = file_results.encode(std::invoke(write, target, path.Array()));
                    return values::require(written.has_value(), values::Rhino_error::unsupported).transform([&] { return *written; });
                });
            });
        },
        values::borrowed(static_cast<const IRhRdkRenderWindow*>(window)));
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

auto transfer_pixels(const values::One_of<IRhRdkRenderWindow::IChannel, IRhRdkPostEffectPipeline::IChannel> auto&, const rasm_rhino_pixels&, std::span<const std::uint8_t>)
    -> std::expected<void, values::Rhino_error> {
    return std::unexpected{values::Rhino_error::unsupported};
}

auto use_channel(IRhRdkRenderWindow& window, const ON_UUID& id, auto operate) -> std::expected<void, values::Rhino_error> {
    const auto held = std::unique_ptr<IRhRdkRenderWindow::IChannel, decltype([](IRhRdkRenderWindow::IChannel* opened) static { opened->Close(); })>{window.OpenChannel(id)};
    return values::present(dynamic_cast<IRhRdkRenderWindow::IChannelEx*>(held.get()), values::Rhino_error::missing).and_then(std::move(operate));
}

auto transfer_pixels(IRhRdkRenderWindow& window, const rasm_rhino_pixels& block, auto pixels, const ON_UUID& id) -> std::expected<void, values::Rhino_error> {
    return use_channel(window, id, [&](IRhRdkRenderWindow::IChannelEx& held) { return transfer_pixels(held, block, pixels); });
}

template <typename Byte>
auto transfer_channel(const rasm_rhino_channel_source* source, const rasm_rhino_pixels* pixels) noexcept -> rasm_rhino_status {
    return values::boundary(
        [](const rasm_rhino_channel_source& from, const rasm_rhino_pixels& block) {
            return values::elements_of(static_cast<Byte*>(block.data), block.length).and_then([&](std::span<Byte> bytes) {
                const auto lent = [&]<typename Source>(std::type_identity<Source>, const auto&... context) {
                    return values::present(static_cast<Source*>(from.source), values::Rhino_error::invalid).and_then([&](Source& held) { return transfer_pixels(held, block, bytes, context...); });
                };
                return values::visit_enumerator(from.kind,
                    values::Overloaded{
                        [&](magic_enum::enum_constant<rasm_rhino_channel_source_kind_window>) { return lent(std::type_identity<IRhRdkRenderWindow>{}, std::bit_cast<ON_UUID>(from.channel)); },
                        [&](magic_enum::enum_constant<rasm_rhino_channel_source_kind_channel>) { return lent(std::type_identity<const IRhRdkRenderWindow::IChannel>{}); },
                        [&](magic_enum::enum_constant<rasm_rhino_channel_source_kind_effect>) { return lent(std::type_identity<const IRhRdkPostEffectPipeline::IChannel>{}); }
                    });
            });
        },
        values::borrowed(source),
        values::borrowed(pixels));
}

// --- [EFFECTS]

auto run_effects(IRhRdkRenderWindow& window, const rasm_rhino_effect_run& spec, const rasm_rhino_pixels& output, std::span<std::uint8_t> pixels) -> std::expected<void, values::Rhino_error> {
    return values::all(values::flag_set_of(spec.stages), values::flag_set_of(spec.histograms), layout(output, window.Size(), output.pixel_size))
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
            return values::present(pipeline.get(), values::Rhino_error::missing)
                .and_then([&](IRhRdkPostEffectPipeline& held) { return values::require(held.Execute(region, spec.rendering, context, histograms), values::Rhino_error::declined); })
                .and_then([&] { return values::present(pipeline->GetChannelForRead(result, 0U), values::Rhino_error::missing); })
                .and_then([&](const IRhRdkPostEffectPipeline::IChannel& read) { return transfer_pixels(read, output, pixels); });
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [WINDOWS]

extern "C" rasm_rhino_status rasm_rhino_render_window_create(uint32_t document, const void* view, int32_t width, int32_t height, void* _Nullable* _Nonnull window) noexcept {
    return values::boundary(
        values::borrowed(window),
        [=](const ON_3dmView& camera) {
            return values::require(width > 0 && height > 0, values::Rhino_error::out_of_range).and_then([&] { return values::document_of(document); }).and_then([&](const CRhinoDoc& doc) {
                auto held = std::unique_ptr<IRhRdkRenderWindow>{IRhRdkRenderWindow::New(doc, camera)};
                return values::require(held != nullptr && held->SetSize(ON_2iSize{width, height}), values::Rhino_error::declined).transform([&] { return std::move(held); });
            });
        },
        values::borrowed(static_cast<const ON_3dmView*>(view)));
}

extern "C" void rasm_rhino_render_window_destroy(void* _Nullable window) noexcept {
    values::contain([window] { const auto held = std::unique_ptr<IRhRdkRenderWindow>{static_cast<IRhRdkRenderWindow*>(window)}; });
}

extern "C" rasm_rhino_status rasm_rhino_render_window_channel_add(void* window, rasm_rhino_uuid channel, uint32_t pixel_size) noexcept {
    return values::boundary(
        [id = std::bit_cast<ON_UUID>(channel), pixel_size](IRhRdkRenderWindow& target) {
            return values::require(pixel_size != 0U && !ON_UuidIsNil(id), values::Rhino_error::invalid).and_then([&] {
                const auto placed =
                    target.IsChannelAvailable(id)
                        ? use_channel(target, id, [&](const IRhRdkRenderWindow::IChannelEx& held) { return values::require(held.PixelSize() == pixel_size, values::Rhino_error::mismatched); })
                        : values::require(target.AddChannel(id, pixel_size), values::Rhino_error::declined);
                return placed.and_then([&] { return values::require(target.PreAllocateChannel(id), values::Rhino_error::declined); });
            });
        },
        values::borrowed(static_cast<IRhRdkRenderWindow*>(window)));
}

extern "C" rasm_rhino_status rasm_rhino_render_window_channel_show(void* window, rasm_rhino_uuid channel) noexcept {
    return values::boundary([id = std::bit_cast<ON_UUID>(channel)](IRhRdkRenderWindow& target) { return values::require(target.ShowChannel(id), values::Rhino_error::declined); },
        values::borrowed(static_cast<IRhRdkRenderWindow*>(window)));
}

extern "C" rasm_rhino_status rasm_rhino_render_window_save(const void* window, rasm_rhino_text filename, rasm_rhino_uuid renderer, bool saves_alpha, rasm_rhino_render_file_result* result) noexcept {
    return file_written(window, filename, result, std::bind_back(&IRhRdkRenderWindow::SaveRenderImageAs, std::bit_cast<ON_UUID>(renderer), saves_alpha));
}

extern "C" rasm_rhino_status rasm_rhino_render_frame_write(const void* window, rasm_rhino_text filename, rasm_rhino_render_file_result* result) noexcept {
    return file_written(window, filename, result, &IRhRdkRenderWindow::WriteFrameBufferFile);
}

// --- [CHANNELS]

extern "C" rasm_rhino_status rasm_rhino_channel_read(const rasm_rhino_channel_source* source, const rasm_rhino_pixels* pixels) noexcept { return transfer_channel<std::uint8_t>(source, pixels); }

extern "C" rasm_rhino_status rasm_rhino_channel_write(const rasm_rhino_channel_source* source, const rasm_rhino_pixels* pixels) noexcept {
    return transfer_channel<const std::uint8_t>(source, pixels);
}

// --- [EFFECTS]

extern "C" rasm_rhino_status rasm_rhino_render_effects_run(void* window, const rasm_rhino_effect_run* run, const rasm_rhino_pixels* pixels) noexcept {
    return values::boundary(
        [](IRhRdkRenderWindow& target, const rasm_rhino_effect_run& spec, const rasm_rhino_pixels& output) {
            return values::elements_of(static_cast<std::uint8_t*>(output.data), output.length).and_then([&](std::span<std::uint8_t> bytes) { return run_effects(target, spec, output, bytes); });
        },
        values::borrowed(static_cast<IRhRdkRenderWindow*>(window)),
        values::borrowed(run),
        values::borrowed(pixels));
}

extern "C" rasm_rhino_status rasm_rhino_post_effect_report(void* pipeline, int32_t rows, bool* proceed) noexcept {
    return values::boundary(
        values::borrowed(proceed),
        [rows](IRhRdkPostEffectPipeline& running) { return values::require(rows >= 0, values::Rhino_error::out_of_range).transform([&] { return running.ReportProgress(rows); }); },
        values::borrowed(static_cast<IRhRdkPostEffectPipeline*>(pipeline)));
}

}
