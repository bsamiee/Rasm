#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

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

auto frame_of(CRhinoDisplayPipeline& pipeline, double tolerance) -> rasm_rhino_frame {
    using magic_enum::bitwise_operators::operator|;
    double thickness = 0.0;
    const CRhinoViewport* const viewport = pipeline.GetRhinoVP();
    const bool thick = viewport != nullptr && viewport->IsThickDisplayActive(&thickness);
    void* const encoder = (__bridge void*)pipeline.GetMetalRenderCommandEncoder();
    const id<MTLDevice> device = pipeline.GetMetalDevice();
    const CRhinoDisplayEngine* const engine = pipeline.Engine();
    const CDisplayPipelineAttributes* const attributes = pipeline.DisplayAttrs();
    const CChannelAttributes* const active = pipeline.ChannelAttrs();
    const auto channel = active == nullptr ? channels.end() : std::ranges::find(channels, active->m_nActiveChannel, &Channel::channel);
    const rasm_rhino_frame frame{
        .thickness_scale = thick ? thickness : 0.0,
        .print_info = CRhinoPrintInfo::GetActiveDrawPrintInfo(),
        .command_queue = (__bridge void*)pipeline.GetMetalCommandQueue(),
        .render_encoder = nullptr,
        .color_pixel_formats = {},
        .depth_stencil_pixel_format = 0U,
        .raster_sample_count = 0U,
        .flags = (thick ? rasm_rhino_frame_flags_thick_display_active : rasm_rhino_frame_flags_none)
                 | (pipeline.IsDisplayPrecisionErrorGreaterThan(tolerance) ? rasm_rhino_frame_flags_display_precision_error_greater : rasm_rhino_frame_flags_none)
                 | (pipeline.RequiresCompleteDraw() ? rasm_rhino_frame_flags_requires_complete_draw : rasm_rhino_frame_flags_none),
        .reserved = 0U,
    };
    return encoder == nullptr || device == nil || engine == nullptr || attributes == nullptr || channel == channels.end()
               ? frame
               : color_formats.decode(engine->DynamicRangeQuality())
                     .transform([&](MTLPixelFormat color) {
                         const bool resolved = channel->post_processed_resolve && engine->LinearWorkflow().PostProcessFrameBufferOn();
                         const std::array<NSUInteger, 3> counts{static_cast<NSUInteger>(RhinoApp().AppSettings().DisplaySettings().m_MsaaSampleCount), 4U, 2U};
                         const auto supported =
                             resolved ? counts.end() : std::ranges::find_if(counts, [device](NSUInteger count) { return static_cast<bool>([device supportsTextureSampleCount:count]); });
                         rasm_rhino_frame encoded = frame;
                         encoded.render_encoder = encoder;
                         encoded.color_pixel_formats[0] = static_cast<std::uint32_t>(color);
                         encoded.color_pixel_formats[1] = static_cast<std::uint32_t>(channel->technical_color && attributes->m_nTechMask != 0U ? MTLPixelFormatR8Unorm : MTLPixelFormatInvalid);
                         encoded.depth_stencil_pixel_format = static_cast<std::uint32_t>(MTLPixelFormatDepth32Float_Stencil8);
                         encoded.raster_sample_count = static_cast<std::uint32_t>(supported == counts.end() ? NSUInteger{1} : *supported);
                         return encoded;
                     })
                     .value_or(frame);
}

auto lights_of(const CRhinoDisplayEngine& engine) -> std::vector<ON_Light> {
    return std::views::indices(engine.LightCount()) | std::views::transform([&engine](int index) { return borrowed(engine.GetLight(index)); }) | std::views::join | std::ranges::to<std::vector>();
}

auto replace_lights(CRhinoDisplayEngine& engine, std::span<const ON_Light> lights) -> void {
    engine.ClearLights();
    std::ranges::for_each(lights, std::bind_front(&CRhinoDisplayEngine::AddLight, &engine));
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
    return active ? outcome_of(boundary(std::move(restore_state))) : std::expected<void, Refusal>{};
}

}

auto light_list_of(const ON_SimpleArray<ON_Geometry*>& geometry) -> std::expected<std::vector<ON_Light>, Refusal> {
    return decode_each(geometry, [](const ON_Geometry* element) {
        return present(element, Refusal::invalid).and_then([](const ON_Geometry& held) { return cast<ON_Light>(held); }).transform([](const ON_Light& light) { return light; });
    });
}

auto push(CRhinoDisplayPipeline& pipeline,
    std::optional<const ON_Viewport&> projection,
    std::optional<std::span<const ON_Light>> lights,
    Depth_buffer depth,
    bool saves_back_buffer,
    std::optional<bool> color_writing) -> std::expected<Pushed, Refusal> {
    const bool saves_depth = depth == Depth_buffer::clear_and_restore;
    const auto engine = present(pipeline.Engine(), Refusal::declined).and_then([&](std::reference_wrapper<CRhinoDisplayEngine> held) {
        return require(!saves_depth || pipeline.CanSaveDepthBuffer(), Refusal::unsupported).transform([held] { return held; });
    });
    return engine.and_then([&](CRhinoDisplayEngine& target) -> std::expected<Pushed, Refusal> {
        auto previous_lights = lights.transform([&](auto) { return lights_of(target); });
        Pushed pushed{};
        auto rollback = boost::scope::make_scope_exit([&pipeline, &pushed] noexcept { const auto _ = restore(pipeline, pushed); });
        pushed.back_buffer = saves_back_buffer && pipeline.SaveBackBuffer();
        return require(!saves_back_buffer || pushed.back_buffer, Refusal::unsupported)
            .and_then([&] {
                pushed.depth = saves_depth && pipeline.SaveDepthBuffer();
                return require(!saves_depth || pushed.depth, Refusal::unsupported);
            })
            .transform([&] {
                std::ranges::for_each(projection, [&](const ON_Viewport& viewport) {
                    pipeline.PushProjection(viewport);
                    pushed.projection = true;
                });
                pushed.lights = std::move(previous_lights);
                std::ranges::for_each(lights, [&](std::span<const ON_Light> list) { replace_lights(target, list); });
                std::ranges::for_each(color_writing, [&](bool enabled) {
                    target.PushColorWriting(enabled);
                    pushed.color_write = true;
                });
                switch (depth) {
                case Depth_buffer::clear_and_restore:
                case Depth_buffer::clear_in_place:
                    target.ClearDepthBuffer();
                    break;
                case Depth_buffer::unchanged:
                    break;
                }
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
    const CDisplayPipelineAttributes* const attributes = target.m_pDisplayAttrs;
    return build_from(
        [&target, projection, attributes](rasm_rhino_frame_push_flags held, const std::optional<std::vector<ON_Light>>& listed) -> std::expected<std::unique_ptr<rasm_rhino_prior_frame>, Refusal> {
            const bool saves = magic_enum::enum_flags_test(held, rasm_rhino_frame_push_flags_saves_attributes);
            const bool clears = magic_enum::enum_flags_test(held, rasm_rhino_frame_push_flags_clears_depth);
            const bool discards = magic_enum::enum_flags_test(held, rasm_rhino_frame_push_flags_clears_depth_in_place);
            return require(!clears || !discards, Refusal::invalid).and_then([&] { return require(!saves || attributes != nullptr, Refusal::declined); }).and_then([&] {
                auto owned = std::make_unique<rasm_rhino_prior_frame>(target, saves ? std::optional{*attributes} : std::nullopt, Pushed{});
                return push(target,
                    projection,
                    listed.transform([](const std::vector<ON_Light>& list) { return std::span<const ON_Light>{list}; }),
                    clears     ? Depth_buffer::clear_and_restore
                    : discards ? Depth_buffer::clear_in_place
                               : Depth_buffer::unchanged,
                    magic_enum::enum_flags_test(held, rasm_rhino_frame_push_flags_saves_back_buffer),
                    magic_enum::enum_flags_test(held, rasm_rhino_frame_push_flags_disables_color_write) ? std::optional{false} : std::nullopt)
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
