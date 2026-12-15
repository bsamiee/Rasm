#include "rhino/render/windows/effects.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cstdint>
#include <expected>
#include <memory>
#include <span>
#include <utility>

#include "rhino/render/windows/channels.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/pixels.h"

namespace rhino::render {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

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
