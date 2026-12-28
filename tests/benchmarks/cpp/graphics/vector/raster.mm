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

#include "bench/runner.hpp"
#include "graphics/scheduling/status.h"
#include "graphics/session/session.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/primitives.h"
#include "graphics/vector/drawings.h"
#include "graphics/vector/paints.h"
#include "graphics/vector/paths.h"
#include "metal/pictures.hpp"
#include "metal/runner.hpp"

namespace bench {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::uint32_t vector_seed = 0x5EC7'2026U;
constexpr std::array<Extent, 3> resolutions{Extent{.width = 512U, .height = 512U}, Extent{.width = 1920U, .height = 1080U}, Extent{.width = 3840U, .height = 2160U}};
constexpr std::array<std::int64_t, 4> shape_counts{64, 1'024, 16'384, 100'000};
constexpr metal_packed_float3x2 in_place{.rows = {{1, 0}, {0, 1}, {0, 0}}};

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
        return nodes.emplace_back(vector_node{.transform = in_place, .opacity = 1, .kind = kind, .blend_mode = blending_mode_code_normal, .item = static_cast<std::uint32_t>(item)});
    }
};

enum class Stage : std::uint8_t { counted, repeated };

// --- [FIXTURES] ------------------------------------------------------------------------

auto diamond() -> Artwork {
    Artwork held{};
    held.verbs = {vector_verb_move, vector_verb_quadratic, vector_verb_quadratic, vector_verb_quadratic, vector_verb_quadratic, vector_verb_close};
    held.points = {{0, -1}, {0.3F, -0.3F}, {1, 0}, {0.3F, 0.3F}, {0, 1}, {-0.3F, 0.3F}, {-1, 0}, {-0.3F, -0.3F}, {0, -1}};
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
        const metal_packed_float3x2 place{.rows = {{scale * std::cos(turn), scale * std::sin(turn)}, {-scale * std::sin(turn), scale * std::cos(turn)}, {width * share(draws), height * share(draws)}}};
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
    held.points = {{-1, 0}, {-0.6F, -1.1F}, {0.5F, 0.7F}, {1, 0}, {0.7F, 1.2F}, {-0.4F, -0.5F}, {-1, 0}};
    held.paths = {{.verb_count = 4U}};
    held.paints = {{.frame = in_place, .tint = {0.4F, 0.6F, 1, 0.5F}, .kind = vector_paint_kind_solid}};
    held.strokes = {{.width = 1.5F, .miter_limit = 4, .space = vector_width_space_pixels}};
    const auto size = 0.45F * static_cast<float>(std::min(extent.width, extent.height));
    held.node(vector_node_kind_instances, 0U).count = 1U;
    held.nodes.back().transform = {.rows = {{size, 0}, {0, size}, {static_cast<float>(extent.width) / 2, static_cast<float>(extent.height) / 2}}};
    held.instances = {{.step = {.rows = {{shrink * std::cos(turn), shrink * std::sin(turn)}, {-shrink * std::sin(turn), shrink * std::cos(turn)}, {0, 0}}}, .step_count = count}};
    held.node(vector_node_kind_shape, 0U).blend_mode = blending_mode_code_screen;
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

[[gnu::aligned(128)]] auto pictured(benchmark::State& state, Artwork (*make)(Extent, std::uint32_t), vector_view (*look)(Extent), Stage stage) -> void {
    @autoreleasepool {
        const Extent extent = extent_of(state);
        const id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        std::unique_ptr<graphics_session, std::constant_wrapper<graphics_session_close>> session{};
        const auto opened = graphics_session_open([device newMTL4CommandQueue], nullptr, std::out_ptr(session), nullptr);
        MTLTextureDescriptor* const plane = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:extent.width height:extent.height mipmapped:NO];
        plane.storageMode = MTLStorageModePrivate;
        plane.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        const id<MTLTexture> target = [device newTextureWithDescriptor:plane];
        const auto artwork = make(extent, static_cast<std::uint32_t>(state.range(2)));
        const auto measured = test::metal::block_of(artwork.stated()).and_then([&](const std::vector<std::byte>& block) -> std::expected<void, std::string> {
            test::metal::Picture_run picture{session.get(), device, block, {look(extent)}, extent.width, extent.height};
            const auto submit = [&]() -> std::expected<double, std::string> {
                const auto before = graphics_session_usage_read(session.get()).seconds;
                std::ranges::for_each(std::views::repeat(&picture, stage == Stage::counted ? 1 : 0), &test::metal::Picture_run::forget);
                return picture.draw(vector_picture_role_color, target).transform([&] { return graphics_session_usage_read(session.get()).seconds - before; });
            };
            return settle(submit).and_then([&](double) { return measure_gpu(state, 1, submit); });
        });
        verify(state, opened == scheduling_status_done && measured.has_value(), measured.error_or("no session opened"));
    }
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_benchmarks() -> void {
    record_gpu_context();
    const auto registered =
        [](const std::string& name, Artwork (*make)(Extent, std::uint32_t), vector_view (*look)(Extent), Stage stage, std::span<const Extent> sizes, std::span<const std::int64_t> counts) {
            sized(*benchmark::RegisterBenchmark(name, pictured, make, look, stage), sizes, Parameter{.name = "shapes", .values = counts});
        };
    constexpr std::array<Extent, 1> window{Extent{.width = 2'048U, .height = 2'048U}};
    constexpr std::array<std::int64_t, 1> document{100'000};
    constexpr std::array<std::int64_t, 2> folds{129, 1'001};
    registered("vector/scattered/first", scattered, whole_view, Stage::counted, resolutions, shape_counts);
    registered("vector/scattered/again", scattered, whole_view, Stage::repeated, resolutions, shape_counts);
    registered("vector/page_tile", scattered, page_tile, Stage::counted, window, document);
    registered("vector/folded", folded, whole_view, Stage::counted, window, folds);
}

}
