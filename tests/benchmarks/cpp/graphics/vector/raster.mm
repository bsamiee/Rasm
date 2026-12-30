#import <Metal/Metal.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <numbers>
#include <random>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "bench/results.hxx"
#include "bench/runner.hxx"
#include "data/parameters/vectors.h"
#include "graphics/scheduling/queue.h"
#include "graphics/session/session.h"
#include "graphics/shading/color/blending.h"
#include "graphics/vector/drawings.h"
#include "graphics/vector/outlines.h"
#include "graphics/vector/paints.h"
#include "graphics/vector/paths.h"
#include "metal/buffer.hxx"
#include "metal/drawing.hxx"
#include "metal/pictures.hxx"
#include "metal/runner.hxx"

namespace bench {

namespace {

using test::vector::Drawing;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::uint32_t vector_seed = 0x5EC7'2026U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Case {
    Drawing (*made)(vector_view, std::uint32_t);
    std::expected<void, std::string> (*act)(test::metal::Picture_run&, id<MTLTexture>, const Drawing&);
    float scale{1};
    std::array<std::uint32_t, 2> tile{};
};

// --- [FIXTURES] ------------------------------------------------------------------------

auto placed(float scale, float angle, packed_float2 shift) -> packed_float3x2 {
    const auto cosine = scale * std::cos(angle);
    const auto sine = scale * std::sin(angle);
    return {.rows = {{cosine, sine}, {-sine, cosine}, shift}};
}

auto scattered(vector_view view, std::uint32_t count) -> Drawing {
    Drawing held{view, false};
    const auto outline = held.path(
        {.verbs = {vector_verb_move, vector_verb_quadratic, vector_verb_quadratic, vector_verb_quadratic, vector_verb_quadratic, vector_verb_close},
            .points = {
                packed_float2{0, -1},
                packed_float2{0.3F, -0.3F},
                packed_float2{1, 0},
                packed_float2{0.3F, 0.3F},
                packed_float2{0, 1},
                packed_float2{-0.3F, 0.3F},
                packed_float2{-1, 0},
                packed_float2{-0.3F, -0.3F},
                packed_float2{0, -1}
            }});
    constexpr std::uint32_t inks = 32U;
    constexpr std::uint32_t grouped = 8U;
    constexpr auto period = grouped * grouped;
    const std::array strokes{std::uint32_t{vector_none}, Drawing::append(held.strokes, {.width = 0.12F, .miter_limit = 4})};
    const auto starts = std::views::indices(count) | std::views::stride(period);
    held.groups.assign(starts.size(), vector_group{.clip = vector_none, .isolated = 1U});
    held.paints.reserve(inks);
    held.shapes.reserve(count * strokes.size());
    held.nodes.reserve(count * strokes.size() + starts.size());
    std::mt19937 draws{vector_seed};
    std::uniform_real_distribution<float> share{};
    const auto width = static_cast<float>(view.extent[0]);
    const auto height = static_cast<float>(view.extent[1]);
    const auto size = 0.6F * std::sqrt(width * height / static_cast<float>(count));
    std::ranges::for_each(std::views::indices(inks), [&](std::uint32_t ink) {
        held.paints.push_back({.frame = test::vector::unmoved, .tint = {share(draws), share(draws), share(draws), ink % 2U == 0U ? 1.0F : 0.6F}, .kind = vector_paint_kind_solid});
    });
    const auto scatter = [&](std::uint32_t) {
        const auto scale = size * (0.5F + share(draws));
        const auto turn = 2 * std::numbers::pi_v<float> * share(draws);
        const auto place = placed(scale, turn, packed_float2{width * share(draws), height * share(draws)});
        std::ranges::for_each(strokes, [&](std::uint32_t stroke) {
            held.draw(outline, static_cast<std::uint32_t>(draws() % inks)).stroke = stroke;
            held.nodes.back().transform = place;
        });
    };
    std::ranges::for_each(starts, [&](std::uint32_t start) {
        const auto remaining = count - start;
        auto& group = held.node(vector_node_kind_group, start / period);
        group.opacity = 0.8F;
        group.count = static_cast<std::uint32_t>(strokes.size()) * std::min(grouped, remaining);
        std::ranges::for_each(std::views::indices(std::min(period, remaining)), scatter);
    });
    return held;
}

auto folded(vector_view view, std::uint32_t count) -> Drawing {
    constexpr float turn = std::numbers::pi_v<float> / 180;
    constexpr float shrink = 0.99F;
    const auto& [width, height] = view.extent;
    const auto size = 0.45F * static_cast<float>(std::min(width, height));
    Drawing held{view, false};
    const auto outline = held.path(
        {.verbs = {vector_verb_move, vector_verb_cubic, vector_verb_cubic, vector_verb_close},
            .points = {
                packed_float2{-1, 0}, packed_float2{-0.6F, -1.1F}, packed_float2{0.5F, 0.7F}, packed_float2{1, 0}, packed_float2{0.7F, 1.2F}, packed_float2{-0.4F, -0.5F}, packed_float2{-1, 0}
            }});
    held.copies({.step = placed(shrink, turn, packed_float2{0, 0}), .step_count = count},
            [&] {
                held.draw(outline, held.solid({0.4F, 0.6F, 1, 0.5F}), shading_blend_mode_screen).stroke = Drawing::append(held.strokes, {.width = 1.5F, .miter_limit = 4, .unit = vector_unit_pixels});
            })
        .transform = {.rows = {{size, 0}, {0, size}, {static_cast<float>(width) / 2, static_cast<float>(height) / 2}}};
    return held;
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto view_of(Extent extent, float scale = 1, std::array<std::uint32_t, 2> tile = {}) -> vector_view {
    return {
        .transform = {.c0 = {.x = scale, .y = 0, .z = 0}, .c1 = {.x = 0, .y = scale, .z = 0}, .c2 = {.x = 0, .y = 0, .z = 1}},
        .background = {0.06F, 0.07F, 0.09F, 1},
        .origin = {tile[0] * extent.width, tile[1] * extent.height},
        .extent = {extent.width, extent.height},
        .regions = 16U,
        .flatness = 0x1p-4F
    };
}

auto again(test::metal::Picture_run& picture, id<MTLTexture> target, const Drawing&) -> std::expected<void, std::string> { return picture.draw(vector_picture_role_color, target); }

auto first(test::metal::Picture_run& picture, id<MTLTexture> target, const Drawing& drawn) -> std::expected<void, std::string> {
    picture.forget();
    return again(picture, target, drawn);
}

auto picked(test::metal::Picture_run& picture, id<MTLTexture>, const Drawing& drawn) -> std::expected<void, std::string> {
    const auto topmost = drawn.nodes.back().transform.rows[2];
    return picture.hits(std::span{&topmost, 1UZ}, 1U, 0).and_then([&](const std::vector<vector_hit>& hits) -> std::expected<void, std::string> {
        return hits.front().node + 2U == drawn.nodes.size() ? std::expected<void, std::string>{} : std::unexpected{std::string{"A click named another node than the topmost"}};
    });
}

[[gnu::aligned(128)]] auto pictured(benchmark::State& state, const Case& stated) -> void {
    @autoreleasepool {
        const Extent extent = extent_of(state);
        const id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        const id<MTL4CommandQueue> queue = [device newMTL4CommandQueue];
        const id<MTLTexture> target = extent.texture(device);
        const auto artwork = stated.made(view_of(extent, stated.scale, stated.tile), static_cast<std::uint32_t>(state.range(2)));
        std::unique_ptr<graphics_session, std::constant_wrapper<graphics_session_destroy>> session{};
        const auto opened = queue != nil && target != nil ? call<graphics_session_open>(queue, nullptr, std::out_ptr(session))
                                                          : std::expected<void, std::string>{std::unexpect, "Cannot allocate the drawing target and queue"};
        const auto measured = opened.and_then([&] { return test::metal::block_of(artwork.stated()); })
                                  .and_then([&](const std::vector<std::byte>& block) {
                                      test::metal::Picture_run picture{*session, device, block, {artwork.view}, extent};
                                      return again(picture, target, artwork).and_then([&] {
                                          return measure_gpu(state, device, [&] {
                                              const auto before = graphics_session_usage_read(session.get()).seconds;
                                              return stated.act(picture, target, artwork).transform([&] { return graphics_session_usage_read(session.get()).seconds - before; });
                                          });
                                      });
                                  })
                                  .transform([&] {
                                      const auto texels = test::metal::texels<Texel>(target);
                                      return std::ranges::any_of(texels, [first = texels.front().lanes](const Texel& texel) { return texel.lanes != first; });
                                  });
        verify(state, measured.value_or(false), measured.error_or("The drawing left the picture blank"));
    }
}

[[gnu::aligned(128)]] auto moved(benchmark::State& state) -> void {
    const auto extent = extent_of(state);
    auto artwork = scattered(view_of(extent), static_cast<std::uint32_t>(state.range(2)));
    const auto stated = artwork.stated();
    const auto changed = test::metal::block_of(stated).transform([&](const std::vector<std::byte>& before) {
        artwork.nodes.back().transform.rows[2].x += 8;
        vector_change change{};
        std::vector<std::byte> room(before.size());
        const auto used = measure(state, [&] { return vector_drawing_write(&stated, before.data(), &change, room.data(), room.size(), nullptr); });
        const auto place = vector_view_changed(artwork.view, change);
        return used == before.size() && place.extent[0] > 0U && place.extent[0] < extent.width / 16U;
    });
    verify(state, changed.value_or(false), changed.error_or("The change of one node is lost or covers the page"));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_benchmarks() -> void {
    record_gpu_context();
    constexpr Extent frame{.width = 3840U, .height = 2160U};
    constexpr Extent tile{.width = 2'048U, .height = 2'048U};
    const Parameter documents{.name = "shapes", .values = {1'024, 100'000}};
    const Parameter large{.name = documents.name, .values = {documents.values.back()}};
    const auto registered = [](const std::string& name, const Case& stated, Extent size, const Parameter& shapes) static {
        sized(*benchmark::RegisterBenchmark(name, pictured, stated), std::span{&size, 1UZ}, shapes);
    };
    registered("vector/scattered/first", {.made = scattered, .act = first}, frame, documents);
    registered("vector/scattered/again", {.made = scattered, .act = again}, frame, documents);
    registered("vector/scattered/picked", {.made = scattered, .act = picked}, frame, large);
    registered("vector/page_tile", {.made = scattered, .act = first, .scale = 8, .tile = {3U, 5U}}, tile, large);
    registered("vector/folded", {.made = folded, .act = first}, tile, {.name = documents.name, .values = {1'001}});
    benchmark::RegisterBenchmark("vector/moved", moved)->ArgNames({"width", "height", documents.name})->Args({frame.width, frame.height, documents.values.back()})->Unit(benchmark::kMicrosecond);
}

}
