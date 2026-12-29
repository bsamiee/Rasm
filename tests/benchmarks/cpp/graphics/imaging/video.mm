#include <benchmark/state.h>

#include <array>
#include <cmath>
#include <cstdint>
#include <memory>
#include <span>

#include "graphics/imaging/presets.h"
#include "graphics/imaging/video/codecs.h"
#include "graphics/imaging/video/glitch.h"
#include "graphics/imaging/video/playback.h"
#include "metal/runner.hxx"
#include "workloads.hxx"

namespace bench::imaging {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array<std::int64_t, 2> copy_counts{1, 4};
constexpr std::array<std::int64_t, 2> block_forms{0, 1};
constexpr shading_color_pixel codes{.encoding = {.primaries = shading_color_primaries_rec709, .transfer = shading_color_transfer_srgb}, .alpha = shading_color_alpha_premultiplied};

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto taped(const benchmark::State& state) -> Work {
    constexpr auto light = 0.25F;
    imaging_video video{
        .path = {
            .standard = imaging_video_standard_ntsc,
            .links = {{.channel = {.wiring = imaging_video_wiring_composite}, .tape = imaging_video_tape_vhs, .copies = static_cast<std::uint32_t>(state.range(2))}},
            .receiver = imaging_video_receiver_comb,
            .seed = 1U
        }
    };
    video.path.receiver.gamma = video.path.standard.gamma;
    return {
        .plan = {imaging_video_plan, video},
        .given = {{.role = imaging_video_role_picture, .content = evenly(Texel::of(light, light, light))}},
        .wanted = imaging_video_role_seen,
        .expected = [](std::span<const Texel> texels) static { return varied(texels) && std::abs(mean_of(texels) - double{light}) < 0.3 * double{light}; }
    };
}

auto saved(const benchmark::State& state) -> Work {
    struct History {
        imaging_jpeg_copy copy;
        imaging_jpeg_history history;
    };

    const auto made = std::make_shared<History>(History{.copy = {.coding = {.quality = 25, .color = imaging_jpeg_color_ycbcr_420}}});
    made->history = {.copies = &made->copy, .copy_count = 1U, .pixels = codes};
    return {
        .plan = {imaging_jpeg_plan, std::shared_ptr<const imaging_jpeg_history>{made, &made->history}},
        .given = {{.role = imaging_jpeg_role_picture, .content = shaded}},
        .wanted = imaging_jpeg_role_saved,
        .expected = redrawn(extent_of(state).width)
    };
}

auto streamed(const benchmark::State& state) -> Work {
    const auto [width, height] = extent_of(state);
    auto stream = imaging_codec_stream_datamosh;
    stream.interval = 1.0F / 60.0F;
    stream.frame = 1U;
    stream.partition = imaging_codec_partition_quadtree;
    stream.partition.form = static_cast<float>(state.range(2));
    stream.drag.field = {.across = {4.0F, 0.0F}, .down = {0.0F, 4.0F}, .span = -stream.interval, .fit = shading_picture_fit_covering};
    return {
        .plan = {imaging_codec_plan, imaging_codec{.stream = stream, .fields = nullptr, .pixels = codes}},
        .given =
            {{.role = imaging_codec_role_picture, .content = shaded},
                {.role = imaging_codec_role_drag,
                    .size = Extent{.width = width / 4U, .height = height / 4U},
                    .content = [](std::uint32_t x, std::uint32_t y) static { return Texel::of(2.0F * std::sin(static_cast<float>(x) / 40.0F), std::cos(static_cast<float>(y) / 40.0F), 1.0F); }}},
        .wanted = imaging_codec_role_shown,
        .expected = redrawn(width),
        .followed = true
    };
}

auto torn(const benchmark::State& state) -> Work {
    return {
        .plan =
            {imaging_glitch_plan,
                imaging_glitch{
                    .glitch =
                        {.blocks = {.density = 0.4F, .gain = 1.0F, .spacing = 0.02F, .levels = 4U, .layers = 1U},
                            .layout = imaging_glitch_layout_nested,
                            .divided = 0.6F,
                            .shift = {0.1F, 0.02F},
                            .heading = {1.0F, 0.0F},
                            .split = {0.01F, 0.0F},
                            .lean = {.x = 1.0F, .y = 0.0F, .z = -1.0F},
                            .follow = {.x = 1.0F, .y = 1.0F, .z = 1.0F},
                            .light = {.rgb = {.x = 0.299F, .y = 0.587F, .z = 0.114F}},
                            .aspect = 2.0F,
                            .band = 0.1F,
                            .torn = 0.4F,
                            .ragged = 0.05F,
                            .strip = 0.01F,
                            .smear = 0.5F,
                            .chroma = 1.0F,
                            .stops = 3.0F,
                            .wrap = shading_texture_wrap_periodic},
                    .fields = nullptr,
                    .pixels = codes
                }},
        .given = {{.role = imaging_glitch_role_picture, .content = shaded}},
        .wanted = imaging_glitch_role_torn,
        .expected = redrawn(extent_of(state).width)
    };
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_video() -> void {
    const auto frame = std::span{frames}.first(1U);
    register_plan("imaging/video/tape", taped, frame, Parameter{.name = "copies", .values = copy_counts});
    register_plan("imaging/video/jpeg", saved, frame);
    register_plan("imaging/video/codec", streamed, frame, Parameter{.name = "form", .values = block_forms});
    register_plan("imaging/video/glitch", torn, frame);
}

}
