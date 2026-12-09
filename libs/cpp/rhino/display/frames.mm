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
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/display/display.h"
#include "rhino/display/state.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/status.hpp"

// --- [MODELS] --------------------------------------------------------------------------

struct rasm_rhino_prior_frame {
    std::optional<CDisplayPipelineAttributes> attributes;
    rasm::rhino::display::Pushed pushed;
};

namespace rasm::rhino::display {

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
                 | (pipeline.IsDisplayPrecisionErrorGreaterThan(tolerance) ? rasm_rhino_frame_flags_display_precision_error_greater : rasm_rhino_frame_flags_none),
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
    for (const ON_Light& light : lights) {
        engine.AddLight(light);
    }
}

auto read_depth(CRhinoDisplayPipeline& pipeline, int frame_height, rasm_rhino_viewport_rectangle region, std::span<float> pixels, std::optional<float&> min_depth, std::optional<float&> max_depth)
    -> std::expected<void, Refusal> {
    if (region.width <= 0 || region.height <= 0 || region.top < 0 || std::int64_t{region.top} + region.height > frame_height) {
        return std::unexpected{Refusal::invalid};
    }
    const auto width = static_cast<std::size_t>(region.width);
    const auto height = static_cast<std::size_t>(region.height);
    if (width > std::numeric_limits<std::size_t>::max() / height || pixels.size() < width * height) {
        return std::unexpected{Refusal::invalid};
    }
    float low = 0.0F;
    float high = 0.0F;
    const bool read =
        pipeline.GetDepthBuffer(pixels.data(), region.left, frame_height - region.top - region.height, region.width, region.height, min_depth ? &low : nullptr, max_depth ? &high : nullptr);
    return require(read, Refusal::declined).transform([&] {
        for (const std::size_t row : std::views::indices(height / 2U)) {
            std::ranges::swap_ranges(pixels.subspan(row * width, width), pixels.subspan((height - 1U - row) * width, width));
        }
        if (min_depth) {
            *min_depth = low;
        }
        if (max_depth) {
            *max_depth = high;
        }
    });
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
          bool clears_depth,
          bool saves_back_buffer,
          bool disables_color_write) -> std::expected<Pushed, Refusal> {
    return present(pipeline.Engine(), Refusal::declined).and_then([&](CRhinoDisplayEngine& engine) -> std::expected<Pushed, Refusal> {
        Pushed pushed{.lights = std::nullopt, .projection = false, .depth = false, .back_buffer = false, .color_write = false};
        bool committed = false;
        const auto rollback = boost::scope::make_scope_exit([&] {
            if (!committed) {
                restore(pipeline, pushed);
            }
        });
        if (saves_back_buffer) {
            if (!pipeline.SaveBackBuffer()) {
                return std::unexpected{Refusal::unsupported};
            }
            pushed.back_buffer = true;
        }
        if (clears_depth) {
            if (!pipeline.CanSaveDepthBuffer() || !pipeline.SaveDepthBuffer()) {
                return std::unexpected{Refusal::unsupported};
            }
            pushed.depth = true;
        }
        if (projection) {
            pipeline.PushProjection(*projection);
            pushed.projection = true;
        }
        if (lights) {
            pushed.lights = lights_of(engine);
            replace_lights(engine, *lights);
        }
        if (clears_depth) {
            engine.ClearDepthBuffer();
        }
        if (disables_color_write) {
            engine.PushColorWriting(false);
            pushed.color_write = true;
        }
        committed = true;
        return pushed;
    });
}

auto restore(CRhinoDisplayPipeline& pipeline, const Pushed& pushed) -> void {
    CRhinoDisplayEngine* const engine = pipeline.Engine();
    if (engine == nullptr) {
        return;
    }
    if (pushed.color_write) {
        engine->PopColorWriting();
    }
    if (pushed.depth) {
        pipeline.RestoreDepthBuffer();
    }
    if (pushed.back_buffer) {
        pipeline.RestoreBackBuffer();
    }
    if (pushed.lights) {
        replace_lights(*engine, *pushed.lights);
    }
    if (pushed.projection) {
        pipeline.PopProjection();
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_display_frame_read(void* pipeline, double tolerance, rasm_rhino_frame* frame) noexcept {
    return status_of(positive(tolerance).transform([pipeline](double held) { return frame_of(*static_cast<CRhinoDisplayPipeline*>(pipeline), held); }), *frame);
}

extern "C" rasm_rhino_status rasm_rhino_display_frame_push(
    void* pipeline, const void* _Nullable projection, const void* _Nullable lights, rasm_rhino_frame_push_flags flags, rasm_rhino_prior_frame* _Nullable* _Nonnull prior) noexcept {
    CRhinoDisplayPipeline& target = *static_cast<CRhinoDisplayPipeline*>(pipeline);
    const CDisplayPipelineAttributes* const attributes = target.m_pDisplayAttrs;
    return status_of(build_from(
                         [&target, projection, attributes](rasm_rhino_frame_push_flags held, const std::optional<std::vector<ON_Light>>& listed) {
                             const bool saves = magic_enum::enum_flags_test(held, rasm_rhino_frame_push_flags_saves_attributes);
                             return require(!saves || attributes != nullptr, Refusal::declined)
                                 .and_then([&] {
                                     return push(target,
                                                 borrowed(static_cast<const ON_Viewport*>(projection)),
                                                 listed.transform([](const std::vector<ON_Light>& list) { return std::span<const ON_Light>{list}; }),
                                                 magic_enum::enum_flags_test(held, rasm_rhino_frame_push_flags_clears_depth),
                                                 magic_enum::enum_flags_test(held, rasm_rhino_frame_push_flags_saves_back_buffer),
                                                 magic_enum::enum_flags_test(held, rasm_rhino_frame_push_flags_disables_color_write));
                                 })
                                 .transform([saves, attributes](Pushed pushed) {
                                     auto owned = std::make_unique<rasm_rhino_prior_frame>(std::nullopt, std::move(pushed));
                                     if (saves) {
                                         owned->attributes.emplace(*attributes);
                                     }
                                     return owned;
                                 });
                         },
                         flag_set_of(flags),
                         lights == nullptr
                             ? std::expected<std::optional<std::vector<ON_Light>>, Refusal>{std::nullopt}
                             : light_list_of(*static_cast<const ON_SimpleArray<ON_Geometry*>*>(lights)).transform([](std::vector<ON_Light> list) { return std::optional{std::move(list)}; })),
                     *prior);
}

extern "C" rasm_rhino_status rasm_rhino_display_frame_pop(void* pipeline, rasm_rhino_prior_frame* prior) noexcept {
    CRhinoDisplayPipeline& target = *static_cast<CRhinoDisplayPipeline*>(pipeline);
    const std::unique_ptr<rasm_rhino_prior_frame> adopted{prior};
    return status_of(require(target.Engine() != nullptr && (!adopted->attributes || target.m_pDisplayAttrs != nullptr), Refusal::declined).and_then([&target, &adopted] {
        CRhinoDisplayEngine& engine = *target.Engine();
        const bool color_ok = !std::exchange(adopted->pushed.color_write, false) || engine.PopColorWriting();
        const bool depth_ok = !std::exchange(adopted->pushed.depth, false) || target.RestoreDepthBuffer();
        const bool back_ok = !std::exchange(adopted->pushed.back_buffer, false) || target.RestoreBackBuffer();
        restore(target, adopted->pushed);
        if (adopted->attributes) {
            *target.m_pDisplayAttrs = *adopted->attributes;
        }
        return require(color_ok && depth_ok && back_ok, Refusal::declined);
    }));
}

extern "C" rasm_rhino_status rasm_rhino_display_depth_read(
    void* pipeline, int32_t frame_height, rasm_rhino_viewport_rectangle region, float* pixels, size_t count, float* _Nullable min_depth, float* _Nullable max_depth) noexcept {
#pragma clang unsafe_buffer_usage begin
    const std::span<float> buffer{pixels, count};
#pragma clang unsafe_buffer_usage end
    return status_of(read_depth(*static_cast<CRhinoDisplayPipeline*>(pipeline), frame_height, region, buffer, borrowed(min_depth), borrowed(max_depth)));
}

}
