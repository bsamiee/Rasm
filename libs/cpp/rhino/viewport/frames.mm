#import <Metal/MTLDevice.h>
#import <Metal/MTLPixelFormat.h>
#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum_bitwise.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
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

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/core/status.hpp"
#include "rhino/viewport/display.h"
#include "rhino/viewport/state.hpp"

// --- [MODELS] --------------------------------------------------------------------------

struct rasm_rhino_prior_frame {
    std::reference_wrapper<CRhinoDisplayPipeline> pipeline;
    std::optional<CDisplayPipelineAttributes> attributes;
    rasm::rhino::viewport::Pushed pushed;
};

namespace rasm::rhino::viewport {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Channel {
    UINT channel;
    bool technical_color{};
    bool post_processed_resolve{};
};

struct Attachments {
    void* render_encoder;
    MTLPixelFormat color;
    MTLPixelFormat technical_color;
    MTLPixelFormat depth_stencil;
    NSUInteger samples;
};

// --- [TABLES] --------------------------------------------------------------------------

constexpr auto channels = std::to_array<Channel>({
    {.channel = CSupportChannels::SC_PREDRAWOBJECTS, .technical_color = true},
    {.channel = CSupportChannels::SC_POSTDRAWOBJECTS},
    {.channel = CSupportChannels::SC_DRAWFOREGROUND},
    {.channel = CSupportChannels::SC_DRAWOVERLAY, .post_processed_resolve = true},
});

constexpr Correspondence color_formats{
    Row{.encoded = CRhinoDisplayEngine::EDynamicRange::DR_STANDARD, .decoded = MTLPixelFormatRGBA8Unorm},
    Row{.encoded = CRhinoDisplayEngine::EDynamicRange::DR_MEDIUM, .decoded = MTLPixelFormatRGBA16Float},
    Row{.encoded = CRhinoDisplayEngine::EDynamicRange::DR_HIGH, .decoded = MTLPixelFormatRGBA32Float},
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto attachments_of(CRhinoDisplayPipeline& pipeline) -> std::optional<Attachments> {
    void* const encoder = (__bridge void*)pipeline.GetMetalRenderCommandEncoder();
    const id<MTLDevice> device = pipeline.GetMetalDevice();
    const CRhinoDisplayEngine* const engine = pipeline.Engine();
    const CDisplayPipelineAttributes* const attributes = pipeline.DisplayAttrs();
    const CChannelAttributes* const active = pipeline.ChannelAttrs();
    const auto channel = active == nullptr ? channels.end() : std::ranges::find(channels, active->m_nActiveChannel, &Channel::channel);
    return encoder == nullptr || device == nil || engine == nullptr || attributes == nullptr || channel == channels.end()
               ? std::nullopt
               : color_formats.decode(engine->DynamicRangeQuality())
                     .transform([&](MTLPixelFormat color) {
                         const bool resolved = channel->post_processed_resolve && engine->LinearWorkflow().PostProcessFrameBufferOn();
                         const std::array<NSUInteger, 3> counts{static_cast<NSUInteger>(RhinoApp().AppSettings().DisplaySettings().m_MsaaSampleCount), 4U, 2U};
                         const auto supported =
                             resolved ? counts.end() : std::ranges::find_if(counts, [device](NSUInteger count) { return static_cast<bool>([device supportsTextureSampleCount:count]); });
                         return std::optional{Attachments{
                             .render_encoder = encoder,
                             .color = color,
                             .technical_color = channel->technical_color && attributes->m_nTechMask != 0U ? MTLPixelFormatR8Unorm : MTLPixelFormatInvalid,
                             .depth_stencil = MTLPixelFormatDepth32Float_Stencil8,
                             .samples = supported == counts.end() ? NSUInteger{1} : *supported,
                         }};
                     })
                     .value_or(std::nullopt);
}

auto frame_of(CRhinoDisplayPipeline& pipeline, double tolerance) -> rasm_rhino_frame {
    using magic_enum::bitwise_operators::operator|;
    double thickness = 0.0;
    const CRhinoViewport* const viewport = pipeline.GetRhinoVP();
    const bool thick = viewport != nullptr && viewport->IsThickDisplayActive(&thickness);
    const auto attachments = attachments_of(pipeline).value_or(Attachments{});
    return {
        .thickness_scale = thick ? thickness : 0.0,
        .print_info = CRhinoPrintInfo::GetActiveDrawPrintInfo(),
        .command_queue = (__bridge void*)pipeline.GetMetalCommandQueue(),
        .render_encoder = attachments.render_encoder,
        .color_pixel_formats = {static_cast<std::uint32_t>(attachments.color), static_cast<std::uint32_t>(attachments.technical_color)},
        .depth_stencil_pixel_format = static_cast<std::uint32_t>(attachments.depth_stencil),
        .raster_sample_count = static_cast<std::uint32_t>(attachments.samples),
        .flags = (thick ? rasm_rhino_frame_flags_thick_display_active : rasm_rhino_frame_flags_none)
                 | (pipeline.IsDisplayPrecisionErrorGreaterThan(tolerance) ? rasm_rhino_frame_flags_display_precision_error_greater : rasm_rhino_frame_flags_none)
                 | (pipeline.RequiresCompleteDraw() ? rasm_rhino_frame_flags_requires_complete_draw : rasm_rhino_frame_flags_none),
        .reserved = 0U,
    };
}

auto lights_of(const CRhinoDisplayEngine& engine) -> std::vector<ON_Light> {
    const int count = engine.LightCount();
    std::vector<ON_Light> lights;
    lights.reserve(static_cast<std::size_t>(count));
    lights.append_range(std::views::indices(count) | std::views::transform([&engine](int index) { return borrowed(engine.GetLight(index)); }) | std::views::join);
    return lights;
}

auto replace_lights(CRhinoDisplayEngine& engine, const std::ranges::input_range auto& lights) -> void {
    engine.ClearLights();
    std::ranges::for_each(lights, [&engine](const ON_Light& light) { engine.AddLight(light); });
}

auto read_depth(CRhinoDisplayPipeline& pipeline, int frame_height, rasm_rhino_viewport_rectangle region, std::span<float> pixels, std::optional<float&> min_depth, std::optional<float&> max_depth)
    -> std::expected<void, Refusal> {
    const ON_2iSize frame = pipeline.GetFrameSize();
    const auto width = static_cast<std::size_t>(region.width);
    const auto height = static_cast<std::size_t>(region.height);
    return require(region.width > 0 && region.height > 0 && region.left >= 0 && region.top >= 0 && frame_height <= frame.cy && std::int64_t{region.left} + region.width <= frame.cx
                       && std::int64_t{region.top} + region.height <= frame_height && width <= pixels.size() / height,
        Refusal::invalid)
        .and_then([&] {
            float low = 0.0F;
            float high = 0.0F;
            return require(
                pipeline.GetDepthBuffer(pixels.data(), region.left, frame_height - region.top - region.height, region.width, region.height, min_depth ? &low : nullptr, max_depth ? &high : nullptr),
                Refusal::declined)
                .transform([&] {
                    std::ranges::for_each(std::views::indices(height / 2U),
                        [&](std::size_t row) { const auto _ = std::ranges::swap_ranges(pixels.subspan(row * width, width), pixels.subspan((height - 1U - row) * width, width)); });
                    std::ranges::fill(min_depth, low);
                    std::ranges::fill(max_depth, high);
                });
        });
}

template <std::invocable Restore>
auto restore_when(bool active, Restore restore_state) noexcept -> std::expected<void, Refusal> {
    return active ? unpooled_catch(outcome_of, std::move(restore_state)) : std::expected<void, Refusal>{};
}

}

auto light_list_of(const ON_SimpleArray<ON_Geometry*>& geometry) -> std::expected<std::vector<std::reference_wrapper<const ON_Light>>, Refusal> {
    return decode_each(geometry, [](const ON_Geometry* element) static { return geometry_of<ON_Light>(element); });
}

auto push(CRhinoDisplayPipeline& pipeline, const Frame_change& change) -> std::expected<Pushed, Refusal> {
    const bool saves_depth = change.depth == Depth_buffer::clear_and_restore;
    const bool saves_back_buffer = change.back_buffer == Back_buffer::save_and_restore;
    return present(pipeline.Engine(), Refusal::declined).and_then([&](CRhinoDisplayEngine& engine) {
        Pushed pushed{};
        auto rollback = boost::scope::make_scope_exit([&pipeline, &pushed] noexcept { const auto _ = restore(pipeline, pushed); });
        return require(!saves_depth || pipeline.CanSaveDepthBuffer(), Refusal::unsupported)
            .and_then([&] {
                pushed.back_buffer = saves_back_buffer && pipeline.SaveBackBuffer();
                return require(pushed.back_buffer == saves_back_buffer, Refusal::unsupported);
            })
            .and_then([&] {
                pushed.depth = saves_depth && pipeline.SaveDepthBuffer();
                return require(pushed.depth == saves_depth, Refusal::unsupported);
            })
            .transform([&] {
                std::ranges::for_each(change.projection, [&](const ON_Viewport& viewport) {
                    pipeline.PushProjection(viewport);
                    pushed.projection = true;
                });
                std::ranges::for_each(change.lights, [&](auto lights) {
                    pushed.lights = lights_of(engine);
                    replace_lights(engine, lights);
                });
                std::ranges::for_each(change.color_writing == Color_writing::unchanged ? std::nullopt : borrowed(&engine), [&](CRhinoDisplayEngine& target) {
                    target.PushColorWriting(change.color_writing == Color_writing::enabled);
                    pushed.color_write = true;
                });
                std::ranges::for_each(change.depth == Depth_buffer::unchanged ? std::nullopt : borrowed(&engine), &CRhinoDisplayEngine::ClearDepthBuffer);
                rollback.set_active(false);
                return std::move(pushed);
            });
    });
}

auto restore(CRhinoDisplayPipeline& pipeline, const Pushed& pushed) noexcept -> std::expected<void, Refusal> {
    const std::array results{
        restore_when(pushed.color_write, [&] { return present(pipeline.Engine(), Refusal::declined).transform([](CRhinoDisplayEngine& held) { const auto _ = held.PopColorWriting(); }); }),
        restore_when(pushed.lights.has_value(), [&] { return present(pipeline.Engine(), Refusal::declined).transform([&](CRhinoDisplayEngine& held) { replace_lights(held, *pushed.lights); }); }),
        restore_when(pushed.projection,
            [&] {
                pipeline.PopProjection();
                return std::expected<void, Refusal>{};
            }),
        restore_when(pushed.depth, [&] { return require(pipeline.RestoreDepthBuffer(), Refusal::declined); }),
        restore_when(pushed.back_buffer, [&] { return require(pipeline.RestoreBackBuffer(), Refusal::declined); }),
    };
    const auto failed = std::ranges::find_if(results, std::not_fn(&std::expected<void, Refusal>::has_value));
    return failed == results.end() ? std::expected<void, Refusal>{} : *failed;
}

namespace {

auto push_frame(CRhinoDisplayPipeline& target, std::optional<const ON_Viewport&> projection, std::optional<const ON_SimpleArray<ON_Geometry*>&> lights, rasm_rhino_frame_push_flags flags)
    -> std::expected<std::unique_ptr<rasm_rhino_prior_frame>, Refusal> {
    const auto attributes = borrowed(std::as_const(target.m_pDisplayAttrs));
    return build_from(
        [&target, projection, attributes](
            rasm_rhino_frame_push_flags held, const std::optional<std::vector<std::reference_wrapper<const ON_Light>>>& listed) -> std::expected<std::unique_ptr<rasm_rhino_prior_frame>, Refusal> {
            const auto set = [held](rasm_rhino_frame_push_flags flag) { return magic_enum::enum_flags_test(held, flag); };
            const bool saves = set(rasm_rhino_frame_push_flags_saves_attributes);
            const bool clears = set(rasm_rhino_frame_push_flags_clears_depth);
            const bool discards = set(rasm_rhino_frame_push_flags_clears_depth_in_place);
            return require(!clears || !discards, Refusal::invalid).and_then([&] { return require(!saves || attributes, Refusal::declined); }).and_then([&] {
                auto owned = std::make_unique<rasm_rhino_prior_frame>(target, saves ? std::optional{*attributes} : std::nullopt, Pushed{});
                return push(target,
                    {
                        .projection = projection,
                        .lights = listed.transform([](const auto& list) static { return std::span{list}; }),
                        .depth = clears     ? Depth_buffer::clear_and_restore
                                 : discards ? Depth_buffer::clear_in_place
                                            : Depth_buffer::unchanged,
                        .back_buffer = set(rasm_rhino_frame_push_flags_saves_back_buffer) ? Back_buffer::save_and_restore : Back_buffer::unchanged,
                        .color_writing = set(rasm_rhino_frame_push_flags_disables_color_write) ? Color_writing::disabled : Color_writing::unchanged,
                    })
                    .transform([&owned](Pushed pushed) noexcept {
                        owned->pushed = std::move(pushed);
                        return std::move(owned);
                    });
            });
        },
        flag_set_of(flags),
        decode_optional(lights, light_list_of));
}

auto pop_frame(std::unique_ptr<rasm_rhino_prior_frame> frame) noexcept -> std::expected<void, Refusal> {
    CRhinoDisplayPipeline& pipeline = frame->pipeline.get();
    const auto attributes = restore_when(
        frame->attributes.has_value(), [&] { return present(pipeline.m_pDisplayAttrs, Refusal::declined).transform([&](CDisplayPipelineAttributes& target) { target = *frame->attributes; }); });
    const auto state = restore(pipeline, frame->pushed);
    return attributes ? state : attributes;
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_display_frame_read(void* pipeline, double tolerance, rasm_rhino_frame* frame) noexcept {
    return boundary(borrowed(frame), [pipeline, tolerance] {
        return build_from(
            [](CRhinoDisplayPipeline& target, double held) { return frame_of(target, held); }, present(static_cast<CRhinoDisplayPipeline*>(pipeline), Refusal::invalid), positive(tolerance));
    });
}

extern "C" rasm_rhino_status rasm_rhino_display_frame_push(
    void* pipeline, const void* _Nullable projection, const void* _Nullable lights, rasm_rhino_frame_push_flags flags, rasm_rhino_prior_frame* _Nullable* _Nonnull prior) noexcept {
    return boundary(borrowed(prior), [pipeline, projection, lights, flags] {
        return present(static_cast<CRhinoDisplayPipeline*>(pipeline), Refusal::invalid).and_then([projection, lights, flags](CRhinoDisplayPipeline& target) {
            return push_frame(target, borrowed(static_cast<const ON_Viewport*>(projection)), borrowed(static_cast<const ON_SimpleArray<ON_Geometry*>*>(lights)), flags);
        });
    });
}

extern "C" rasm_rhino_status rasm_rhino_display_frame_pop(void* pipeline, rasm_rhino_prior_frame* _Nullable prior) noexcept {
    return boundary([pipeline, prior] {
        return present(prior, Refusal::invalid).and_then([&](rasm_rhino_prior_frame& saved) {
            return require(&saved.pipeline.get() == pipeline, Refusal::mismatched).and_then([&] { return pop_frame(std::unique_ptr<rasm_rhino_prior_frame>{&saved}); });
        });
    });
}

extern "C" rasm_rhino_status rasm_rhino_display_depth_read(
    void* pipeline, int32_t frame_height, rasm_rhino_viewport_rectangle region, float* pixels, size_t count, float* _Nullable min_depth, float* _Nullable max_depth) noexcept {
    return boundary([pipeline, frame_height, region, pixels, count, min_depth, max_depth] {
        return build_from([frame_height, region, min_depth, max_depth](
                              CRhinoDisplayPipeline& target, std::span<float> buffer) { return read_depth(target, frame_height, region, buffer, borrowed(min_depth), borrowed(max_depth)); },
            present(static_cast<CRhinoDisplayPipeline*>(pipeline), Refusal::invalid),
            elements_of(pixels, count));
    });
}

}
