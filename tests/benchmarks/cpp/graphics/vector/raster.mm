#import <Metal/Metal.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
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
#include "graphics/vector/paints.h"
#include "graphics/vector/paths.h"
#include "metal/buffer.hxx"
#include "metal/pictures.hxx"
#include "metal/runner.hxx"

namespace bench {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::uint32_t vector_seed = 0x5EC7'2026U;
constexpr packed_float3x2 in_place{.rows = {{1, 0}, {0, 1}, {0, 0}}};

// --- [TYPES] ---------------------------------------------------------------------------

struct Artwork {
    std::span<const vector_verb> verbs{};
    std::span<const packed_float2> points{};
    vector_path path{.verb_count = static_cast<std::uint32_t>(verbs.size())};
    std::vector<vector_node> nodes{};
    std::vector<vector_shape> shapes{};
    std::vector<vector_group> groups{};
    std::vector<vector_instances> instances{};
    vector_stroke stroke{};
    std::vector<vector_paint> paints{};

    auto stated() const -> vector_drawing {
        return {
            .paths = {.paths = &path, .path_count = 1U, .verbs = verbs.data(), .verb_count = verbs.size(), .points = points.data(), .point_count = points.size()},
            .nodes = nodes.data(),
            .node_count = nodes.size(),
            .shapes = shapes.data(),
            .shape_count = shapes.size(),
            .groups = groups.data(),
            .group_count = groups.size(),
            .instances = instances.data(),
            .instances_count = instances.size(),
            .strokes = &stroke,
            .stroke_count = 1U,
            .paints = paints.data(),
            .paint_count = paints.size()
        };
    }
};

struct Case {
    Artwork (*made)(Extent, std::uint32_t);
    std::expected<void, std::string> (*act)(test::metal::Picture_run&, id<MTLTexture>, const Artwork&);
    float scale{1};
    std::array<std::uint32_t, 2> tile{};
};

// --- [FIXTURES] ------------------------------------------------------------------------

auto placed(float scale, float angle, packed_float2 shift) -> packed_float3x2 {
    const auto cosine = scale * std::cos(angle);
    const auto sine = scale * std::sin(angle);
    return {.rows = {{cosine, sine}, {-sine, cosine}, shift}};
}

auto scattered(Extent extent, std::uint32_t count) -> Artwork {
    static constexpr std::array verbs{vector_verb_move, vector_verb_quadratic, vector_verb_quadratic, vector_verb_quadratic, vector_verb_quadratic, vector_verb_close};
    static constexpr std::array points{
        packed_float2{0, -1},
        packed_float2{0.3F, -0.3F},
        packed_float2{1, 0},
        packed_float2{0.3F, 0.3F},
        packed_float2{0, 1},
        packed_float2{-0.3F, 0.3F},
        packed_float2{-1, 0},
        packed_float2{-0.3F, -0.3F},
        packed_float2{0, -1}
    };
    constexpr std::uint32_t inks = 32U;
    constexpr std::uint32_t grouped = 8U;
    constexpr auto period = grouped * grouped;
    constexpr std::array strokes{std::uint32_t{vector_none}, 0U};
    const auto starts = std::views::indices(count) | std::views::stride(period);
    Artwork held{.verbs = verbs, .points = points, .groups = std::vector(starts.size(), vector_group{.clip = vector_none, .isolated = 1U}), .stroke = {.width = 0.12F, .miter_limit = 4}};
    held.shapes.reserve(count * strokes.size());
    held.nodes.reserve(count * strokes.size() + starts.size());
    std::mt19937 draws{vector_seed};
    std::uniform_real_distribution<float> share{};
    const auto width = static_cast<float>(extent.width);
    const auto height = static_cast<float>(extent.height);
    const auto size = 0.6F * std::sqrt(width * height / static_cast<float>(count));
    std::ranges::for_each(std::views::indices(inks),
        [&](std::uint32_t ink) { held.paints.push_back({.frame = in_place, .tint = {share(draws), share(draws), share(draws), ink % 2U == 0U ? 1.0F : 0.6F}, .kind = vector_paint_kind_solid}); });
    const auto scatter = [&](std::uint32_t) {
        const auto scale = size * (0.5F + share(draws));
        const auto turn = 2 * std::numbers::pi_v<float> * share(draws);
        const auto place = placed(scale, turn, packed_float2{width * share(draws), height * share(draws)});
        std::ranges::for_each(strokes, [&](std::uint32_t stroke) {
            held.nodes.push_back({.transform = place, .opacity = 1, .kind = vector_node_kind_shape, .blend_mode = shading_blend_mode_normal, .item = static_cast<std::uint32_t>(held.shapes.size())});
            held.shapes.push_back({.path = 0U, .stroke = stroke, .paint = static_cast<std::uint32_t>(draws() % inks), .fill_rule = vector_fill_rule_nonzero});
        });
    };
    std::ranges::for_each(starts, [&](std::uint32_t start) {
        const auto remaining = count - start;
        held.nodes.push_back(
            {.transform = in_place,
                .opacity = 0.8F,
                .kind = vector_node_kind_group,
                .blend_mode = shading_blend_mode_normal,
                .item = start / period,
                .count = static_cast<std::uint32_t>(strokes.size()) * std::min(grouped, remaining)});
        std::ranges::for_each(std::views::indices(std::min(period, remaining)), scatter);
    });
    return held;
}

auto folded(Extent extent, std::uint32_t count) -> Artwork {
    static constexpr std::array verbs{vector_verb_move, vector_verb_cubic, vector_verb_cubic, vector_verb_close};
    static constexpr std::array points{
        packed_float2{-1, 0}, packed_float2{-0.6F, -1.1F}, packed_float2{0.5F, 0.7F}, packed_float2{1, 0}, packed_float2{0.7F, 1.2F}, packed_float2{-0.4F, -0.5F}, packed_float2{-1, 0}
    };
    constexpr float turn = std::numbers::pi_v<float> / 180;
    constexpr float shrink = 0.99F;
    const auto size = 0.45F * static_cast<float>(std::min(extent.width, extent.height));
    return {
        .verbs = verbs,
        .points = points,
        .nodes =
            {{.transform = {.rows = {{size, 0}, {0, size}, {static_cast<float>(extent.width) / 2, static_cast<float>(extent.height) / 2}}},
                 .opacity = 1,
                 .kind = vector_node_kind_instances,
                 .blend_mode = shading_blend_mode_normal,
                 .count = 1U},
                {.transform = in_place, .opacity = 1, .kind = vector_node_kind_shape, .blend_mode = shading_blend_mode_screen}},
        .shapes = {{.path = 0U, .stroke = 0U, .paint = 0U, .fill_rule = vector_fill_rule_nonzero}},
        .instances = {{.step = placed(shrink, turn, packed_float2{0, 0}), .step_count = count}},
        .stroke = {.width = 1.5F, .miter_limit = 4, .unit = vector_unit_pixels},
        .paints = {{.frame = in_place, .tint = {0.4F, 0.6F, 1, 0.5F}, .kind = vector_paint_kind_solid}}
    };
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

auto again(test::metal::Picture_run& picture, id<MTLTexture> target, const Artwork&) -> std::expected<void, std::string> { return picture.draw(vector_picture_role_color, target); }

auto first(test::metal::Picture_run& picture, id<MTLTexture> target, const Artwork& drawn) -> std::expected<void, std::string> {
    picture.forget();
    return again(picture, target, drawn);
}

auto picked(test::metal::Picture_run& picture, id<MTLTexture>, const Artwork& drawn) -> std::expected<void, std::string> {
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
        const auto artwork = stated.made(extent, static_cast<std::uint32_t>(state.range(2)));
        std::unique_ptr<graphics_session, std::constant_wrapper<graphics_session_destroy>> session{};
        const auto opened = queue != nil && target != nil ? call<graphics_session_open>(queue, nullptr, std::out_ptr(session))
                                                          : std::expected<void, std::string>{std::unexpect, "Cannot allocate the drawing target and queue"};
        const auto measured = opened.and_then([&] { return test::metal::block_of(artwork.stated()); })
                                  .and_then([&](const std::vector<std::byte>& block) {
                                      test::metal::Picture_run picture{*session, device, block, {view_of(extent, stated.scale, stated.tile)}, extent.width, extent.height};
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
    auto artwork = scattered(extent, static_cast<std::uint32_t>(state.range(2)));
    const auto stated = artwork.stated();
    const auto changed = test::metal::block_of(stated).transform([&](const std::vector<std::byte>& before) {
        artwork.nodes.back().transform.rows[2].x += 8;
        vector_change change{};
        std::vector<std::byte> room(before.size());
        const auto used = measure(state, [&] { return vector_drawing_write(&stated, before.data(), &change, room.data(), room.size(), nullptr); });
        const auto place = vector_view_changed(view_of(extent), change);
        return used == before.size() && place.extent[0] > 0U && place.extent[0] < extent.width / 16U;
    });
    verify(state, changed.value_or(false), changed.error_or("The change of one node is lost or covers the page"));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_benchmarks() -> void {
    record_gpu_context();
    constexpr std::array<Extent, 1> frame{Extent{.width = 3840U, .height = 2160U}};
    constexpr std::array<Extent, 1> tile{Extent{.width = 2'048U, .height = 2'048U}};
    constexpr std::array<std::int64_t, 2> documents{1'024, 100'000};
    constexpr std::array<std::int64_t, 1> folds{1'001};
    const auto registered = [](const std::string& name, const Case& stated, std::span<const Extent> sizes, std::span<const std::int64_t> shapes) static {
        sized(*benchmark::RegisterBenchmark(name, pictured, stated), sizes, Parameter{.name = "shapes", .values = shapes});
    };
    registered("vector/scattered/first", {.made = scattered, .act = first}, frame, documents);
    registered("vector/scattered/again", {.made = scattered, .act = again}, frame, documents);
    registered("vector/scattered/picked", {.made = scattered, .act = picked}, frame, std::span{documents}.last(1U));
    registered("vector/page_tile", {.made = scattered, .act = first, .scale = 8, .tile = {3U, 5U}}, tile, std::span{documents}.last(1U));
    registered("vector/folded", {.made = folded, .act = first}, tile, folds);
    benchmark::RegisterBenchmark("vector/moved", moved)->ArgNames({"width", "height", "shapes"})->Args({frame.front().width, frame.front().height, documents.back()})->Unit(benchmark::kMicrosecond);
}

}
