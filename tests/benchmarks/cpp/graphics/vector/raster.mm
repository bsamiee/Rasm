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
#include "metal/pictures.hxx"
#include "metal/runner.hxx"

namespace bench {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::uint32_t vector_seed = 0x5EC7'2026U;
constexpr packed_float3x2 in_place{.rows = {{1, 0}, {0, 1}, {0, 0}}};

// --- [TYPES] ---------------------------------------------------------------------------

struct Artwork {
    std::vector<vector_verb> verbs{};
    std::vector<packed_float2> points{};
    std::vector<vector_path> paths{};
    std::vector<vector_node> nodes{};
    std::vector<vector_shape> shapes{};
    std::vector<vector_group> groups{};
    std::vector<vector_instances> instances{};
    std::vector<vector_stroke> strokes{};
    std::vector<vector_paint> paints{};

    auto stated() const -> vector_drawing {
        return {
            .paths = {.paths = paths.data(), .path_count = paths.size(), .verbs = verbs.data(), .verb_count = verbs.size(), .points = points.data(), .point_count = points.size()},
            .nodes = nodes.data(),
            .node_count = nodes.size(),
            .shapes = shapes.data(),
            .shape_count = shapes.size(),
            .groups = groups.data(),
            .group_count = groups.size(),
            .instances = instances.data(),
            .instances_count = instances.size(),
            .strokes = strokes.data(),
            .stroke_count = strokes.size(),
            .paints = paints.data(),
            .paint_count = paints.size()
        };
    }

    auto node(vector_node_kind kind, std::size_t item) -> vector_node& {
        return nodes.emplace_back(vector_node{.transform = in_place, .opacity = 1, .kind = kind, .blend_mode = shading_blend_mode_normal, .item = static_cast<std::uint32_t>(item)});
    }
};

struct Case {
    Artwork (*made)(Extent, std::uint32_t);
    vector_view (*seen)(Extent);
    std::expected<void, std::string> (*act)(test::metal::Picture_run&, id<MTLTexture>, const Artwork&);
};

// --- [FIXTURES] ------------------------------------------------------------------------

auto diamond() -> Artwork {
    Artwork held{};
    held.verbs = {vector_verb_move, vector_verb_quadratic, vector_verb_quadratic, vector_verb_quadratic, vector_verb_quadratic, vector_verb_close};
    held.points = {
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
    held.paths = {{.verb_count = 6U}};
    return held;
}

auto scattered(Extent extent, std::uint32_t count) -> Artwork {
    constexpr std::uint32_t inks = 32U;
    constexpr std::uint32_t grouped = 8U;
    auto held = diamond();
    std::mt19937 draws{vector_seed};
    std::uniform_real_distribution<float> share{};
    const auto width = static_cast<float>(extent.width);
    const auto height = static_cast<float>(extent.height);
    const auto size = 0.6F * std::sqrt(width * height / static_cast<float>(count));
    std::ranges::for_each(std::views::indices(inks),
        [&](std::uint32_t ink) { held.paints.push_back({.frame = in_place, .tint = {share(draws), share(draws), share(draws), ink % 2U == 0U ? 1.0F : 0.6F}, .kind = vector_paint_kind_solid}); });
    held.strokes = {{.width = 0.12F, .miter_limit = 4}};
    std::ranges::for_each(std::views::indices(count), [&](std::uint32_t shape) {
        const auto row = static_cast<std::uint32_t>(held.groups.size());
        const bool opens = shape % (grouped * grouped) == 0U;
        std::ranges::for_each(std::views::repeat(row, opens ? 1 : 0), [&](std::uint32_t group) {
            held.node(vector_node_kind_group, group).count = 2U * std::min(grouped, count - shape);
            held.nodes.back().opacity = 0.8F;
            held.groups.push_back({.clip = vector_none, .isolated = 1U});
        });
        const auto scale = size * (0.5F + share(draws));
        const auto turn = 2 * std::numbers::pi_v<float> * share(draws);
        const packed_float3x2 place{.rows = {{scale * std::cos(turn), scale * std::sin(turn)}, {-scale * std::sin(turn), scale * std::cos(turn)}, {width * share(draws), height * share(draws)}}};
        std::ranges::for_each(std::array{std::uint32_t{vector_none}, 0U}, [&](std::uint32_t stroke) {
            held.node(vector_node_kind_shape, held.shapes.size()).transform = place;
            held.shapes.push_back({.path = 0U, .stroke = stroke, .paint = static_cast<std::uint32_t>(draws() % inks), .fill_rule = vector_fill_rule_nonzero});
        });
    });
    return held;
}

auto folded(Extent extent, std::uint32_t count) -> Artwork {
    constexpr float turn = std::numbers::pi_v<float> / 180;
    constexpr float shrink = 0.99F;
    Artwork held{};
    held.verbs = {vector_verb_move, vector_verb_cubic, vector_verb_cubic, vector_verb_close};
    held.points = {packed_float2{-1, 0}, packed_float2{-0.6F, -1.1F}, packed_float2{0.5F, 0.7F}, packed_float2{1, 0}, packed_float2{0.7F, 1.2F}, packed_float2{-0.4F, -0.5F}, packed_float2{-1, 0}};
    held.paths = {{.verb_count = 4U}};
    held.paints = {{.frame = in_place, .tint = {0.4F, 0.6F, 1, 0.5F}, .kind = vector_paint_kind_solid}};
    held.strokes = {{.width = 1.5F, .miter_limit = 4, .unit = vector_unit_pixels}};
    const auto size = 0.45F * static_cast<float>(std::min(extent.width, extent.height));
    held.node(vector_node_kind_instances, 0U).count = 1U;
    held.nodes.back().transform = {.rows = {{size, 0}, {0, size}, {static_cast<float>(extent.width) / 2, static_cast<float>(extent.height) / 2}}};
    held.instances = {{.step = {.rows = {{shrink * std::cos(turn), shrink * std::sin(turn)}, {-shrink * std::sin(turn), shrink * std::cos(turn)}, {0, 0}}}, .step_count = count}};
    held.node(vector_node_kind_shape, 0U).blend_mode = shading_blend_mode_screen;
    held.shapes = {{.path = 0U, .stroke = 0U, .paint = 0U, .fill_rule = vector_fill_rule_nonzero}};
    return held;
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto whole_view(Extent extent) -> vector_view {
    return {
        .transform = {.c0 = {.x = 1, .y = 0, .z = 0}, .c1 = {.x = 0, .y = 1, .z = 0}, .c2 = {.x = 0, .y = 0, .z = 1}},
        .background = {0.06F, 0.07F, 0.09F, 1},
        .extent = {extent.width, extent.height},
        .regions = 16U,
        .flatness = 0x1p-4F
    };
}

auto page_tile(Extent extent) -> vector_view {
    constexpr float page = 8;
    auto view = whole_view(extent);
    view.transform.c0.x = page;
    view.transform.c1.y = page;
    std::ranges::copy(std::array{3U * extent.width, 5U * extent.height}, std::begin(view.origin));
    return view;
}

auto again(test::metal::Picture_run& picture, id<MTLTexture> target, const Artwork& /*drawn*/) -> std::expected<void, std::string> { return picture.draw(vector_picture_role_color, target); }

auto first(test::metal::Picture_run& picture, id<MTLTexture> target, const Artwork& drawn) -> std::expected<void, std::string> {
    picture.forget();
    return again(picture, target, drawn);
}

auto picked(test::metal::Picture_run& picture, id<MTLTexture> /*target*/, const Artwork& drawn) -> std::expected<void, std::string> {
    const auto topmost = drawn.nodes.back().transform.rows[2];
    return picture.hits(std::span{&topmost, 1UZ}, 1U, 0).and_then([&](const std::vector<vector_hit>& hits) -> std::expected<void, std::string> {
        return hits.front().node + 2U == drawn.nodes.size() ? std::expected<void, std::string>{} : std::unexpected{std::string{"A click named another node than the topmost"}};
    });
}

[[gnu::aligned(128)]] auto pictured(benchmark::State& state, const Case& stated) -> void {
    @autoreleasepool {
        const Extent extent = extent_of(state);
        const id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        const id<MTLTexture> target = device != nil ? picture_of(device, extent) : nil;
        const auto artwork = stated.made(extent, static_cast<std::uint32_t>(state.range(2)));
        std::unique_ptr<graphics_session, std::constant_wrapper<graphics_session_destroy>> session{};
        const id<MTL4CommandQueue> queue = [device newMTL4CommandQueue];
        const auto opened = queue != nil && target != nil ? call<graphics_session_open>(queue, nullptr, std::out_ptr(session))
                                                          : std::expected<void, std::string>{std::unexpect, "Cannot create a Metal 4 queue or drawing target"};
        const auto measured = opened.and_then([&] { return test::metal::block_of(artwork.stated()); })
                                  .and_then([&](const std::vector<std::byte>& block) {
                                      test::metal::Picture_run picture{*session, device, block, {stated.seen(extent)}, extent.width, extent.height};
                                      return again(picture, target, artwork).and_then([&] {
                                          return measure_gpu(state, [&] {
                                              const auto before = graphics_session_usage_read(session.get()).seconds;
                                              return stated.act(picture, target, artwork).transform([&] { return graphics_session_usage_read(session.get()).seconds - before; });
                                          });
                                      });
                                  })
                                  .transform([&] {
                                      const auto texels = texels_of(target);
                                      return std::ranges::any_of(texels, [first = texels.front().lanes](const Texel& texel) { return texel.lanes != first; });
                                  });
        verify(state, measured.value_or(false), measured.error_or("The drawing left the picture blank"));
    }
}

[[gnu::aligned(128)]] auto moved(benchmark::State& state) -> void {
    const auto extent = extent_of(state);
    auto artwork = scattered(extent, static_cast<std::uint32_t>(state.range(2)));
    const auto stated = artwork.stated();
    const auto before = test::metal::block_of(stated).value_or(std::vector<std::byte>{});
    artwork.nodes.back().transform.rows[2].x += 8;
    vector_change change{};
    std::vector<std::byte> room(before.size());
    const auto used = measure(state, [&] { return vector_drawing_write(&stated, before.data(), &change, room.data(), room.size(), nullptr); });
    const auto place = vector_view_changed(whole_view(extent), change);
    verify(state, used == before.size() && place.extent[0] > 0U && place.extent[0] < extent.width / 16U, "The change of one node is lost or covers the page");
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
    registered("vector/scattered/first", {.made = scattered, .seen = whole_view, .act = first}, frame, documents);
    registered("vector/scattered/again", {.made = scattered, .seen = whole_view, .act = again}, frame, documents);
    registered("vector/scattered/picked", {.made = scattered, .seen = whole_view, .act = picked}, frame, std::span{documents}.last(1U));
    registered("vector/page_tile", {.made = scattered, .seen = page_tile, .act = first}, tile, std::span{documents}.last(1U));
    registered("vector/folded", {.made = folded, .seen = whole_view, .act = first}, tile, folds);
    benchmark::RegisterBenchmark("vector/moved", moved)->ArgNames({"width", "height", "shapes"})->Args({frame.front().width, frame.front().height, documents.back()})->Unit(benchmark::kMicrosecond);
}

}
