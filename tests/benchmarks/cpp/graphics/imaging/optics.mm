#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <variant>
#include <vector>

#include "bench/deterministic_lcg.hpp"
#include "cases.hpp"

extern "C" {
#include "graphics/imaging/optics/bloom.h"
#include "graphics/imaging/optics/bokeh.h"
#include "graphics/imaging/optics/bokeh_depth.h"
#include "graphics/imaging/optics/convolution.h"
#include "graphics/imaging/optics/diffraction.h"
#include "graphics/imaging/optics/edge_sources.h"
#include "graphics/imaging/optics/edges.h"
#include "graphics/imaging/optics/flares.h"
#include "graphics/imaging/optics/kuwahara.h"
#include "graphics/imaging/optics/maps.h"
#include "graphics/imaging/optics/moments.h"
#include "graphics/imaging/optics/outlines.h"
#include "graphics/imaging/optics/sharpen.h"
#include "graphics/imaging/optics/tone.h"
#include "graphics/imaging/optics/vignette.h"
}

namespace rasm::bench::imaging {

namespace {

using test::metal::Commit_mode;
using test::metal::Compute_error;
using test::metal::Compute_harness;
using test::metal::Dispatch;
using test::metal::Stitched_graph;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Outline_mode : std::uint8_t {
    silhouette,
    identity_crease_jfa,
};

enum class Warp_kind : std::uint8_t {
    planar,
    displacement_twirl,
    displacement_turbulence,
    reprojection_polar,
    shaken,
};

// --- [MODELS] --------------------------------------------------------------------------

struct Convolution_row {
    std::string_view name;
    std::uint32_t side;
    bool tiled;
};

struct Outline_row {
    std::string_view name;
    Outline_mode mode;
};

struct Warp_row {
    std::string_view name;
    Warp_kind kind;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::array<Convolution_row, 6> convolution_rows{
    Convolution_row{.name = "imaging/convolution/3x3", .side = 3U, .tiled = false},
    Convolution_row{.name = "imaging/convolution/5x5", .side = 5U, .tiled = false},
    Convolution_row{.name = "imaging/convolution/9x9", .side = 9U, .tiled = false},
    Convolution_row{.name = "imaging/convolution_tiled/3x3", .side = 3U, .tiled = true},
    Convolution_row{.name = "imaging/convolution_tiled/5x5", .side = 5U, .tiled = true},
    Convolution_row{.name = "imaging/convolution_tiled/9x9", .side = 9U, .tiled = true},
};

constexpr std::array<Outline_row, 2> outline_rows{
    Outline_row{.name = "imaging/optics/outlines/silhouette", .mode = Outline_mode::silhouette},
    Outline_row{.name = "imaging/optics/outlines/identity_crease_jfa", .mode = Outline_mode::identity_crease_jfa},
};

constexpr std::array<Warp_row, 5> warp_rows{
    Warp_row{.name = "imaging/optics/warped/planar", .kind = Warp_kind::planar},
    Warp_row{.name = "imaging/optics/warped/displacement_twirl", .kind = Warp_kind::displacement_twirl},
    Warp_row{.name = "imaging/optics/warped/displacement_turbulence", .kind = Warp_kind::displacement_turbulence},
    Warp_row{.name = "imaging/optics/warped/reprojection_polar", .kind = Warp_kind::reprojection_polar},
    Warp_row{.name = "imaging/optics/warped/shaken", .kind = Warp_kind::shaken},
};

constexpr std::array downsamples{Bloom_downsample{.weighted = 1U}, Bloom_downsample{.weighted = 0U}};
constexpr std::array<std::int64_t, 2> bloom_levels{4, 8};
constexpr std::array<std::int64_t, 3> bokeh_radii_values{4, 16, 48};
constexpr std::array<std::int64_t, 2> ghost_pass_counts{2, 4};
constexpr std::array<std::int64_t, 2> edge_filter_counts{2, 4};
constexpr std::array<std::int64_t, 2> diffraction_band_counts{4, 12};
constexpr std::array<std::int64_t, 2> flare_ghost_counts{4, 12};
constexpr std::array<std::int64_t, 2> box_reaches{4, 16};
constexpr std::array<std::int64_t, 3> kuwahara_radii{4, 8, 12};
constexpr std::array<std::int64_t, 2> tone_slice_counts{4, 8};
constexpr std::array<std::int64_t, 2> warp_sample_counts{1, 4};
constexpr std::array<std::array<std::int64_t, 2>, 1> full_hd_only{full_hd};

constexpr std::int32_t quadrant_reach = 4;
constexpr Kuwahara_sectors_parameters default_sector_settings{.radius = 6.0F, .sharpness = 8.0F, .eccentricity = 1.0F};
constexpr rasm_metal_iris_parameters default_iris{.blades = 6, .rotation = 0.0F, .roundness = 0.5F, .obstruction = 0.0F, .squeeze = 1.0F, .circumradius = 1.0F};

constexpr std::array<float, 18> scharr_gradients{
    3.0F / 32.0F,
    0.0F,
    -3.0F / 32.0F,
    10.0F / 32.0F,
    0.0F,
    -10.0F / 32.0F,
    3.0F / 32.0F,
    0.0F,
    -3.0F / 32.0F,
    3.0F / 32.0F,
    10.0F / 32.0F,
    3.0F / 32.0F,
    0.0F,
    0.0F,
    0.0F,
    -3.0F / 32.0F,
    -10.0F / 32.0F,
    -3.0F / 32.0F,
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto binomial_of(std::uint32_t side) -> std::vector<float> {
    const auto row = std::ranges::fold_left(std::views::indices(side - 1U), std::vector{1.0F}, [](std::vector<float> held, std::size_t) {
        return std::views::indices(held.size() + 1U)
               | std::views::transform([&held](std::size_t at) { return (at < held.size() ? held[at] : 0.0F) + (at > 0U ? held[at - 1U] : 0.0F); })
               | std::ranges::to<std::vector>();
    });
    const float total = std::ranges::fold_left(row, 0.0F, std::plus{});
    return std::views::indices(row.size() * row.size())
           | std::views::transform([&row, total](std::size_t at) { return row[at / row.size()] * row[at % row.size()] / (total * total); })
           | std::ranges::to<std::vector>();
}

auto radii_of(const Compute_harness& harness, Extent extent, float radius) -> std::expected<id<MTLTexture>, Compute_error> {
    Deterministic_lcg lcg{imaging_seed ^ extent.width ^ static_cast<std::uint32_t>(radius)};
    const auto radii =
        std::views::indices(extent.pixels()) | std::views::transform([&](std::size_t) { return radius * static_cast<float>(0.5 + (0.5 * lcg.next_unit())); }) | std::ranges::to<std::vector>();
    return harness.texture(extent.size(), MTLPixelFormatR32Float, sampled_usage, std::as_bytes(std::span{radii}));
}

auto quadrature_rule_of(const Compute_harness& harness) -> std::expected<id<MTLTexture>, Compute_error> {
    constexpr std::array<std::array<float, 4>, 4> nodes{
        std::array{-0.86113631F, 0.34785485F, 0.0F, 0.0F},
        std::array{-0.33998104F, 0.65214515F, 0.0F, 0.0F},
        std::array{0.33998104F, 0.65214515F, 0.0F, 0.0F},
        std::array{0.86113631F, 0.34785485F, 0.0F, 0.0F},
    };
    return harness.texture(MTLSizeMake(4U, 1U, 1U), MTLPixelFormatRGBA32Float, sampled_usage, std::as_bytes(std::span{nodes}));
}

auto matching_table_of(const Compute_harness& harness, std::uint32_t bands) -> std::expected<id<MTLTexture>, Compute_error> {
    const auto entries = std::views::indices(bands) | std::views::transform([bands](std::uint32_t idx) {
        const float frac = static_cast<float>(idx) / static_cast<float>(std::max(1U, bands - 1U));
        return std::array{0.8F - 0.5F * frac, 0.5F + 0.4F * std::sin(frac * std::numbers::pi_v<float>), 0.2F + 0.7F * frac, 0.75F + 0.5F * frac};
    }) | std::ranges::to<std::vector>();
    return harness.texture(MTLSizeMake(bands, 1U, 1U), MTLPixelFormatRGBA32Float, sampled_usage, std::as_bytes(std::span{entries}));
}

auto default_anchor(Extent extent, float target_x = 1.2F) noexcept -> Anchor_parameters {
    return Anchor_parameters{
        .camera = default_camera(extent),
        .target = {target_x, 0.4F, -5.0F, 1.0F},
        .position = {static_cast<float>(extent.width) * 0.45F, static_cast<float>(extent.height) * 0.42F},
        .projected = 1U,
    };
}

auto warp_map_record(Warp_kind kind, Extent extent, id<MTLTexture> _Nonnull window_tex) -> std::vector<std::byte> {
    const Map_parameters base{
        .kind = kind == Warp_kind::planar                                                             ? coordinate_map_code_planar
                : kind == Warp_kind::displacement_twirl || kind == Warp_kind::displacement_turbulence ? coordinate_map_code_displacement
                : kind == Warp_kind::reprojection_polar                                               ? coordinate_map_code_reprojection
                                                                                                      : coordinate_map_code_shaken,
        .sampling = rasm_metal_sampling_code_linear,
        .across = rasm_metal_wrap_mode_code_clamp,
        .down = rasm_metal_wrap_mode_code_clamp,
        .reach = 2,
    };
    const auto planar = [&] {
        return record_bytes(Planar_map_parameters{
            .map = base,
            .homography = {.rows = {{0.98F, 0.02F, 0.0F, 4.0F}, {-0.02F, 0.98F, 0.0F, 3.0F}, {0.0F, 0.0F, 1.0F, 0.0F}, {0.0F, 0.0F, 0.0F, 1.0F}}},
        });
    };
    const auto twirl = [&] {
        const Displacement_map_parameters head{.map = base, .center = {0.5F, 0.5F}, .field = displacement_code_twirl};
        const Twirl_parameters body{.angle = 0.75F, .radius = 0.45F, .falloff = 1.5F, .arms = 3, .arm_offset = 0.1F};
        const auto body_bytes = std::bit_cast<std::array<std::byte, sizeof(Twirl_parameters)>>(body);
        return record_bytes(head, body_bytes);
    };
    const auto turbulence = [&] {
        const Displacement_map_parameters head{.map = base, .center = {0.5F, 0.5F}, .field = displacement_code_turbulence};
        const Turbulence_parameters body{.source = default_noise(), .amount = {0.05F, 0.05F}, .seed = default_seed(0U)};
        const auto body_bytes = std::bit_cast<std::array<std::byte, sizeof(Turbulence_parameters)>>(body);
        return record_bytes(head, body_bytes);
    };
    const auto reprojection_polar = [&] {
        const Reprojection_map_parameters reproj{
            .map = base,
            .output = default_projection(extent, rasm_metal_projection_code_stereographic),
            .input = default_projection(extent, rasm_metal_projection_code_rectilinear),
            .turn = {0.0F, 0.0F, 0.0F, 1.0F},
            .output_window = table_handle(window_tex),
            .input_window = table_handle(window_tex),
        };
        const Polar_map_parameters polar{
            .map = {.kind = coordinate_map_code_polar, .sampling = rasm_metal_sampling_code_linear, .across = rasm_metal_wrap_mode_code_clamp, .down = rasm_metal_wrap_mode_code_clamp, .reach = 2},
            .inverse = 1U,
            .center = {0.5F, 0.5F},
        };
        const std::array parts{record_bytes(reproj), record_bytes(polar)};
        return concat_records(parts);
    };
    const auto shaken = [&] {
        return record_bytes(Shaken_map_parameters{
            .map = base,
            .shake = {.rate = 1.5F, .amplitude = {0.015F, 0.01F}, .rotation = 0.03F, .zoom = 1.02F, .octaves = {.detail = 3.0F, .roughness = 0.5F, .lacunarity = 2.0F}, .seed = default_seed(0U)},
            .time = 1.25F,
            .motion = identity_frame(),
            .placed = identity_frame(),
        });
    };
    switch (kind) {
    case Warp_kind::planar:
        return planar();
    case Warp_kind::displacement_twirl:
        return twirl();
    case Warp_kind::displacement_turbulence:
        return turbulence();
    case Warp_kind::reprojection_polar:
        return reprojection_polar();
    case Warp_kind::shaken:
        return shaken();
    }
}

// --- [WORKLOADS] -----------------------------------------------------------------------

[[gnu::aligned(128)]] auto convolution_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, Convolution_row row) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(uploaded_value(harness, centered(row.side)),
            uploaded_value(harness, rasm_metal_grid_origin{}),
            uploaded(harness, binomial_of(row.side)),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U))
            .transform([&](const auto& held) {
                const auto& [window, origin, taps, output, first, second] = held;
                const auto frame = [&](id<MTLTexture> input) {
                    return Dispatch{
                        .entry = row.tiled ? "convolution_tiled" : "convolution",
                        .grid = extent.size(),
                        .buffers = {{.index = 0, .buffer = window}, {.index = 1, .buffer = origin}, {.index = 2, .buffer = taps}},
                        .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = input}},
                        .threadgroup = row.tiled ? std::optional{tile_group} : std::nullopt,
                    };
                };
                return Workload{
                    .frames = {{frame(first)}, {frame(second)}},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes * 2U,
                    .complexity = extent.pixels(),
                };
            });
    });
}

[[gnu::aligned(128)]] auto convolution_tensor_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(uploaded_value(harness, centered(3U)),
            uploaded_value(harness, rasm_metal_grid_origin{}),
            uploaded(harness, scharr_gradients),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U))
            .transform([&](const auto& held) {
                const auto& [window, origin, gradients, output, first, second] = held;
                const auto frame = [&](id<MTLTexture> input) {
                    return Dispatch{
                        .entry = "convolution_tensor_tiled",
                        .grid = extent.size(),
                        .buffers = {{.index = 0, .buffer = window}, {.index = 1, .buffer = origin}, {.index = 2, .buffer = gradients}},
                        .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = input}},
                        .threadgroup = tile_group,
                    };
                };
                return Workload{
                    .frames = {{frame(first)}, {frame(second)}},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes * 2U,
                    .complexity = extent.pixels(),
                };
            });
    });
}

[[gnu::aligned(128)]] auto convolution_edges_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const auto filters = static_cast<std::uint32_t>(state.range(2));
    const auto weights = std::views::indices(filters * 9U) | std::views::transform([](std::size_t idx) { return scharr_gradients[idx % scharr_gradients.size()]; }) | std::ranges::to<std::vector>();
    run_workload(state, context, [&](const Compute_harness& harness) {
        const Convolution_edges params{.window = centered(3U), .response = {.strongest = 0U, .gain = 1.0F}, .count = filters};
        return joined(uploaded_value(harness, params),
            uploaded_value(harness, rasm_metal_grid_origin{}),
            uploaded(harness, weights),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U))
            .transform([&](const auto& held) {
                const auto& [settings, origin, taps, output, first, second] = held;
                const auto frame = [&](id<MTLTexture> input) {
                    return Dispatch{
                        .entry = "convolution_edges_tiled",
                        .grid = extent.size(),
                        .buffers = {{.index = 0, .buffer = settings}, {.index = 1, .buffer = origin}, {.index = 2, .buffer = taps}},
                        .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = input}},
                        .threadgroup = tile_group,
                    };
                };
                return Workload{
                    .frames = {{frame(first)}, {frame(second)}},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes * 2U,
                    .complexity = extent.pixels() * filters,
                };
            });
    });
}

[[gnu::aligned(128)]] auto bloom_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, bool use_heap, Commit_mode mode) -> void {
    const Extent extent = extent_of(state);
    const auto levels = static_cast<std::size_t>(use_heap || mode == Commit_mode::pass_timestamps ? bloom_levels.front() : state.range(2));
    const auto extents = std::views::indices(levels) | std::views::transform([extent](std::size_t level) { return extent.reduced(level + 1U); }) | std::ranges::to<std::vector>();
    const auto merges = std::views::indices(levels) | std::views::transform([levels](std::size_t at) {
        const auto scale = static_cast<float>(levels + 1U - at);
        return Bloom_merge{.fine = 1.0F / scale, .coarse = (scale - 1.0F) / scale};
    }) | std::ranges::to<std::vector>();
    run_workload(state, context, [&](const Compute_harness& harness) -> std::expected<Workload, Compute_error> {
        const NSUInteger heap_bytes = std::ranges::fold_left(extents, NSUInteger{0U}, [](NSUInteger sum, Extent size) { return sum + (size.pixels() * half_texel_bytes * 4U); }) + (4UZ << 20U);
        const auto backing = use_heap ? harness.heap(heap_bytes).transform([](id<MTLHeap> _Nonnull made) -> id<MTLHeap> { return made; }) : std::expected<id<MTLHeap>, Compute_error>{nil};
        return backing.and_then([&](id<MTLHeap> heap_handle) {
            const auto alloc_plane = [&](Extent size) {
                return heap_handle != nil ? test::metal::heap_texture(static_cast<id<MTLHeap> _Nonnull>(heap_handle), size.size(), MTLPixelFormatRGBA16Float, sampled_usage)
                                          : plane_of(harness, size, MTLPixelFormatRGBA16Float);
            };
            const auto planes = [&](std::span<const Extent> sizes) { return test::metal::collected(sizes | std::views::transform(alloc_plane)); };
            return joined(uploaded(harness, downsamples),
                uploaded(harness, merges),
                planes(extents),
                planes(std::span{extents}.first(levels - 1U)),
                plane_of(harness, extent, MTLPixelFormatRGBA32Float),
                image_of(harness, extent, 0U),
                image_of(harness, extent, 1U))
                .transform([&](const auto& held) {
                    const auto& [downsampled, merged, pyramid, blends, target, first, second] = held;
                    const auto size = [&](std::size_t at) { return at == 0U ? extent : extents[at - 1U]; };
                    const auto frame = [&](id<MTLTexture> source) {
                        const auto finer = [&](std::size_t at) { return at == 0U ? source : pyramid[at - 1U]; };
                        const auto blended = [&](std::size_t at) { return at == 0U ? target : at == levels ? pyramid[levels - 1U] : blends[at - 1U]; };
                        return std::views::indices(2U * levels)
                               | std::views::transform([&](std::size_t pass) -> std::variant<Dispatch, test::metal::Fill, test::metal::Copy, test::metal::Render_pass> {
                                     const auto at = pass < levels ? pass : 2U * levels - 1U - pass;
                                     return pass < levels ? Dispatch{.entry = "bloom_downsample",
                                                                .grid = extents[at].size(),
                                                                .buffers = {{.index = 0, .buffer = downsampled, .offset = (at == 0U ? 0U : 1U) * sizeof(Bloom_downsample)}},
                                                                .textures = {{.index = 0, .texture = pyramid[at]}, {.index = 1, .texture = finer(at)}},
                                                                .pass_label = "bloom_downsample",
                                                            }
                                                          : Dispatch{.entry = "bloom_merge",
                                                                .grid = size(at).size(),
                                                                .buffers = {{.index = 0, .buffer = merged, .offset = at * sizeof(Bloom_merge)}},
                                                                .textures = {{.index = 0, .texture = blended(at)}, {.index = 1, .texture = finer(at)}, {.index = 2, .texture = blended(at + 1U)}},
                                                                .pass_label = "bloom_merge",
                                                            };
                                 })
                               | std::ranges::to<std::vector>();
                    };
                    const auto texel = [](std::size_t at) { return at == 0U ? texel_bytes : half_texel_bytes; };
                    return Workload{
                        .frames = {frame(first), frame(second)},
                        .output = target,
                        .heap = heap_handle,
                        .pixels = extent.pixels(),
                        .bytes = std::ranges::fold_left(std::views::indices(levels),
                            0UZ,
                            [&](std::size_t sum, std::size_t at) { return sum + (size(at).pixels() * texel(at) * 3U) + (extents[at].pixels() * half_texel_bytes * 2U); }),
                        .complexity = extent.pixels(),
                        .mode = mode,
                    };
                });
        });
    });
}

[[gnu::aligned(128)]] auto ghosts_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const auto passes = static_cast<std::int32_t>(state.range(2));
    const auto ghost_params = std::views::indices(static_cast<std::size_t>(passes))
                              | std::views::transform([passes](std::size_t idx) { return Ghost_copies{.pass = static_cast<std::int32_t>(idx), .iterations = passes, .modulation = 0.35F}; })
                              | std::ranges::to<std::vector>();
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(uploaded(harness, ghost_params),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U),
            image_of(harness, extent, 2U))
            .transform([&](const auto& held) {
                const auto& [params, even, odd, first, second, wide] = held;
                const std::array pair{even, odd};
                const auto frame = [&](id<MTLTexture> narrow) {
                    return std::views::indices(static_cast<std::size_t>(passes) + 1U)
                           | std::views::transform([&](std::size_t idx) -> std::variant<Dispatch, test::metal::Fill, test::metal::Copy, test::metal::Render_pass> {
                                 return idx == 0U ? Dispatch{.entry = "ghost_sources",
                                                        .grid = extent.size(),
                                                        .textures = {{.index = 0, .texture = pair[0]}, {.index = 1, .texture = narrow}, {.index = 2, .texture = wide}},
                                                    }
                                                  : Dispatch{.entry = "ghost_copies",
                                                        .grid = extent.size(),
                                                        .buffers = {{.index = 0, .buffer = params, .offset = (idx - 1U) * sizeof(Ghost_copies)}},
                                                        .textures = {{.index = 0, .texture = pair[idx % 2U]}, {.index = 1, .texture = pair[(idx - 1U) % 2U]}},
                                                    };
                             })
                           | std::ranges::to<std::vector>();
                };
                return Workload{
                    .frames = {frame(first), frame(second)},
                    .output = pair[static_cast<std::size_t>(passes) % 2U],
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes * (3U + (2U * static_cast<std::size_t>(passes))),
                    .complexity = extent.pixels() * static_cast<std::size_t>(passes),
                };
            });
    });
}

[[gnu::aligned(128)]] auto spread_veiling_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        const Spread_veiling_parameters first_p{
            .degrees_per_pixel = 0.04F,
            .block = {.width = static_cast<std::int32_t>(extent.width), .height = static_cast<std::int32_t>(extent.height), .left = 0, .top = 0},
        };
        const Spread_veiling_parameters second_p{.degrees_per_pixel = 0.06F, .block = first_p.block};
        return joined(uploaded_value(harness, first_p), uploaded_value(harness, second_p), plane_of(harness, extent, MTLPixelFormatRGBA32Float)).transform([&](const auto& held) {
            const auto& [pa, pb, output] = held;
            const auto frame = [&](id<MTLBuffer> settings) {
                return Dispatch{.entry = "spread_veiling", .grid = extent.size(), .buffers = {{.index = 0, .buffer = settings}}, .textures = {{.index = 0, .texture = output}}};
            };
            return Workload{
                .frames = {{frame(pa)}, {frame(pb)}},
                .output = output,
                .pixels = extent.pixels(),
                .bytes = extent.pixels() * texel_bytes,
                .complexity = extent.pixels(),
            };
        });
    });
}

[[gnu::aligned(128)]] auto bokeh_gather_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const auto radius = static_cast<float>(state.range(2));
    run_workload(state, context, [&](const Compute_harness& harness) {
        const rasm_metal_bokeh_gather_parameters parameters{.iris = default_iris, .fringe = 0.0F, .cap = radius};
        const std::array<float, 1> nearest{radius * 0.5F};
        return joined(uploaded_value(harness, parameters),
            uploaded_value(harness, rasm_metal_grid_origin{}),
            radii_of(harness, extent, radius),
            harness.texture(MTLSizeMake(1, 1, 1), MTLPixelFormatR32Float, sampled_usage, std::as_bytes(std::span{nearest})),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U))
            .transform([&](const auto& held) {
                const auto& [settings, origin, radii, minimum, output, first, second] = held;
                const auto frame = [&](id<MTLTexture> source) {
                    return Dispatch{
                        .entry = "bokeh_gather",
                        .grid = extent.size(),
                        .buffers = {{.index = 0, .buffer = settings}, {.index = 1, .buffer = origin}},
                        .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = source}, {.index = 2, .texture = radii}, {.index = 3, .texture = minimum}},
                    };
                };
                return Workload{
                    .frames = {{frame(first)}, {frame(second)}},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * (texel_bytes * 2U + sizeof(float)),
                    .complexity = extent.pixels(),
                };
            });
    });
}

[[gnu::aligned(128)]] auto bokeh_prep_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(plane_of(harness, extent, MTLPixelFormatR32Float),
            plane_of(harness, extent, MTLPixelFormatR32Float),
            r32_plane_of(harness, extent, 0U, 16.0F),
            r32_plane_of(harness, extent, 1U, 16.0F),
            r32_plane_of(harness, extent, 2U, 12.0F))
            .transform([&](const auto& held) {
                const auto& [mag, out_radii, rad_a, rad_b, blurred] = held;
                const auto frame = [&](id<MTLTexture> signed_rad) -> std::vector<std::variant<Dispatch, test::metal::Fill, test::metal::Copy, test::metal::Render_pass>> {
                    return {
                        Dispatch{.entry = "bokeh_magnitude", .grid = extent.size(), .textures = {{.index = 0, .texture = mag}, {.index = 1, .texture = signed_rad}}},
                        Dispatch{
                            .entry = "bokeh_radii",
                            .grid = extent.size(),
                            .textures = {{.index = 0, .texture = out_radii}, {.index = 1, .texture = signed_rad}, {.index = 2, .texture = blurred}},
                        },
                    };
                };
                return Workload{
                    .frames = {frame(rad_a), frame(rad_b)},
                    .output = out_radii,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * sizeof(float) * 5U,
                    .complexity = extent.pixels(),
                };
            });
    });
}

[[gnu::aligned(128)]] auto spread_bokeh_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        const rasm_metal_spread_bokeh_parameters pa{.iris = default_iris, .fringe = 0.08F, .radii = {18.0F, 16.0F, 14.0F, 16.0F}};
        const rasm_metal_spread_bokeh_parameters pb{.iris = default_iris, .fringe = 0.12F, .radii = {24.0F, 22.0F, 20.0F, 22.0F}};
        return joined(uploaded_value(harness, pa), uploaded_value(harness, pb), plane_of(harness, extent, MTLPixelFormatRGBA32Float)).transform([&](const auto& held) {
            const auto& [buf_a, buf_b, output] = held;
            const auto frame = [&](id<MTLBuffer> settings) {
                return Dispatch{.entry = "spread_bokeh", .grid = extent.size(), .buffers = {{.index = 0, .buffer = settings}}, .textures = {{.index = 0, .texture = output}}};
            };
            return Workload{
                .frames = {{frame(buf_a)}, {frame(buf_b)}},
                .output = output,
                .pixels = extent.pixels(),
                .bytes = extent.pixels() * texel_bytes,
                .complexity = extent.pixels(),
            };
        });
    });
}

[[gnu::aligned(128)]] auto diffraction_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const auto bands = static_cast<std::uint32_t>(state.range(2));
    const Extent iris_ext{.width = 64U, .height = 64U};
    const Extent lines_ext{.width = bands, .height = 32U};
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(quadrature_rule_of(harness),
            matching_table_of(harness, bands),
            uploaded_value(harness, rasm_metal_grid_origin{}),
            plane_of(harness, iris_ext, MTLPixelFormatR32Float),
            plane_of(harness, lines_ext, MTLPixelFormatR32Float),
            plane_of(harness, {.width = bands, .height = 1U}, MTLPixelFormatR32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            r32_plane_of(harness, iris_ext, 0U, 2.0F),
            r32_plane_of(harness, iris_ext, 1U, 2.0F))
            .and_then([&](const auto& held) -> std::expected<Workload, Compute_error> {
                const auto& [rule, matching, origin, iris_tex, line_sums, sums_row, output, spec_a, spec_b] = held;
                const Diffraction_iris_parameters iris_p{.iris = default_iris, .rule = table_handle(rule)};
                const Diffraction_lines line_p{
                    .block = {.width = 64, .height = 64, .left = 0, .top = 0},
                    .matching = table_handle(matching),
                };
                const Diffraction_lines diff_p{
                    .block = {.width = static_cast<std::int32_t>(extent.width), .height = static_cast<std::int32_t>(extent.height), .left = 0, .top = 0},
                    .matching = table_handle(matching),
                };
                return joined(uploaded_value(harness, iris_p), uploaded_value(harness, line_p), uploaded_value(harness, diff_p)).transform([&](const auto& bufs) {
                    const auto& [iris_buf, line_buf, diff_buf] = bufs;
                    const auto frame = [&](id<MTLTexture> spectrum) -> std::vector<std::variant<Dispatch, test::metal::Fill, test::metal::Copy, test::metal::Render_pass>> {
                        return {
                            Dispatch{
                                .entry = "diffraction_iris",
                                .grid = iris_ext.size(),
                                .buffers = {{.index = 0, .buffer = iris_buf}},
                                .textures = {{.index = 0, .texture = iris_tex}},
                                .indirect_resources = {rule},
                            },
                            Dispatch{
                                .entry = "diffraction_lines",
                                .grid = lines_ext.size(),
                                .buffers = {{.index = 0, .buffer = line_buf}, {.index = 1, .buffer = origin}},
                                .textures = {{.index = 0, .texture = line_sums}, {.index = 1, .texture = spectrum}},
                                .indirect_resources = {matching},
                            },
                            Dispatch{.entry = "image_sum_columns", .grid = MTLSizeMake(bands, 1U, 1U), .textures = {{.index = 0, .texture = sums_row}, {.index = 1, .texture = line_sums}}},
                            Dispatch{
                                .entry = "diffraction",
                                .grid = extent.size(),
                                .buffers = {{.index = 0, .buffer = diff_buf}, {.index = 1, .buffer = origin}},
                                .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = spectrum}, {.index = 2, .texture = sums_row}},
                                .indirect_resources = {matching},
                            },
                        };
                    };
                    return Workload{
                        .frames = {frame(spec_a), frame(spec_b)},
                        .output = output,
                        .pixels = extent.pixels(),
                        .bytes = extent.pixels() * texel_bytes,
                        .complexity = extent.pixels() * bands,
                    };
                });
            });
    });
}

[[gnu::aligned(128)]] auto spectral_gain_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        const Spectral_gain pa{.width = static_cast<std::int32_t>(extent.width), .exponent = 1.6F, .knee = 0.05F, .coverage = 1.0F};
        const Spectral_gain pb{.width = static_cast<std::int32_t>(extent.width), .exponent = 2.0F, .knee = 0.08F, .coverage = 1.0F};
        return joined(uploaded_value(harness, pa), uploaded_value(harness, pb), plane_of(harness, extent, MTLPixelFormatRGBA32Float)).transform([&](const auto& held) {
            const auto& [buf_a, buf_b, output] = held;
            const auto frame = [&](id<MTLBuffer> settings) {
                return Dispatch{.entry = "spectral_gain", .grid = extent.size(), .buffers = {{.index = 0, .buffer = settings}}, .textures = {{.index = 0, .texture = output}}};
            };
            return Workload{
                .frames = {{frame(buf_a)}, {frame(buf_b)}},
                .output = output,
                .pixels = extent.pixels(),
                .bytes = extent.pixels() * texel_bytes,
                .complexity = extent.pixels(),
            };
        });
    });
}

[[gnu::aligned(128)]] auto edges_pipeline_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(uploaded_value(harness, Edge_fold{.strongest = 0U, .first = 1U}),
            uploaded_value(harness, Edge_fold{.strongest = 0U, .first = 0U}),
            uploaded_value(harness, Edge_response_parameters{.strongest = 0U, .gain = 1.5F}),
            uploaded_value(harness, Edge_seeds{.threshold = 1.45F}),
            uploaded_value(harness, Lines_parameters{.width = 2.0F, .floor = 0.1F}),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatR32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            texel_of(harness, {0.95F, 0.92F, 0.88F, 1.0F}),
            texel_of(harness, {0.06F, 0.07F, 0.09F, 1.0F}),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U),
            image_of(harness, extent, 2U))
            .transform([&](const auto& held) {
                const auto& [fold_first, fold_next, resp_p, seed_p, lines_p, total_a, total_b, resolved, seeds, output, line_col, under_col, resp_a, resp_b, resp_extra] = held;
                const auto frame = [&](id<MTLTexture> resp) -> std::vector<std::variant<Dispatch, test::metal::Fill, test::metal::Copy, test::metal::Render_pass>> {
                    return {
                        Dispatch{
                            .entry = "edge_fold",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = fold_first}},
                            .textures = {{.index = 0, .texture = total_a}, {.index = 1, .texture = resp}, {.index = 2, .texture = total_b}},
                        },
                        Dispatch{
                            .entry = "edge_fold",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = fold_next}},
                            .textures = {{.index = 0, .texture = total_b}, {.index = 1, .texture = resp_extra}, {.index = 2, .texture = total_a}},
                        },
                        Dispatch{
                            .entry = "edge_response",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = resp_p}},
                            .textures = {{.index = 0, .texture = resolved}, {.index = 1, .texture = total_b}},
                        },
                        Dispatch{
                            .entry = "edge_seeds",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = seed_p}},
                            .textures = {{.index = 0, .texture = seeds}, {.index = 1, .texture = resolved}},
                        },
                        Dispatch{
                            .entry = "lines",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = lines_p}},
                            .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = seeds}, {.index = 2, .texture = line_col}, {.index = 3, .texture = under_col}},
                        },
                    };
                };
                return Workload{
                    .frames = {frame(resp_a), frame(resp_b)},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * (texel_bytes * 9U + sizeof(float) * 2U),
                    .complexity = extent.pixels(),
                };
            });
    });
}

[[gnu::aligned(128)]] auto flare_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const auto ghosts = static_cast<std::int32_t>(state.range(2));
    run_workload(state, context, [&](const Compute_harness& harness) {
        const Anchor_parameters anchor_a = default_anchor(extent, 1.2F);
        const Anchor_parameters anchor_b = default_anchor(extent, -1.1F);
        const Flare_occlusion occ_a{.anchor = anchor_a, .radius = 12.0F};
        const Flare_occlusion occ_b{.anchor = anchor_b, .radius = 12.0F};
        const auto make_layer = [&](Anchor_parameters anchor, float gain) {
            return Flare_layer{
                .anchor = anchor,
                .streaks = default_noise(),
                .iris = default_iris,
                .field = default_seed(0U),
                .draws = default_seed(1U),
                .frame = identity_frame(),
                .spectra =
                    {
                        .hotspot = {.first = 0U, .count = 8U, .offset = 0.0F},
                        .starburst = {.first = 8U, .count = 8U, .offset = 0.0F},
                        .bar = {.first = 16U, .count = 8U, .offset = 0.0F},
                        .ring = {.first = 24U, .count = 8U, .offset = 0.0F},
                        .ghosts = {.first = 32U, .count = 16U, .offset = 0.0F},
                    },
                .hotspot_gain = gain,
                .hotspot_size = 0.14F,
                .hotspot_band = 0.04F,
                .starburst_gain = 0.8F,
                .starburst_length = 0.35F,
                .starburst_density = 6.0F,
                .starburst_sharpness = 2.0F,
                .shimmer = 0.2F,
                .bar_gain = 0.5F,
                .bar_length = 0.6F,
                .bar_thickness = 0.02F,
                .bar_turn = {1.0F, 0.0F},
                .ring_gain = 0.4F,
                .ring_radius = 0.32F,
                .ring_width = 0.05F,
                .ring_band = 0.03F,
                .ring_magnification = 1.0F,
                .ghost_gain = 0.6F,
                .ghost_size = 0.09F,
                .ghost_first = -0.8F,
                .ghost_last = 1.4F,
                .ghost_variation = 0.3F,
                .ghost_softness = 0.25F,
                .ghost_count = ghosts,
                .fringe = 0.08F,
            };
        };
        const Extent occ_ext{.width = 25U, .height = 25U};
        return joined(uploaded_value(harness, occ_a),
            uploaded_value(harness, occ_b),
            uploaded_value(harness, make_layer(anchor_a, 1.2F)),
            uploaded_value(harness, make_layer(anchor_b, 1.5F)),
            uploaded_value(harness, rasm_metal_grid_origin{}),
            ramp_of(harness, 48U, 0U),
            plane_of(harness, occ_ext, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U, Content::depth),
            image_of(harness, extent, 1U, Content::depth))
            .transform([&](const auto& held) {
                const auto& [occ_buf_a, occ_buf_b, layer_buf_a, layer_buf_b, origin, table, vis, output, depth_a, depth_b] = held;
                const auto frame =
                    [&](id<MTLBuffer> occ_buf, id<MTLBuffer> layer_buf, id<MTLTexture> depth) -> std::vector<std::variant<Dispatch, test::metal::Fill, test::metal::Copy, test::metal::Render_pass>> {
                    return {
                        Dispatch{
                            .entry = "flare_occlusion",
                            .grid = occ_ext.size(),
                            .buffers = {{.index = 0, .buffer = occ_buf}},
                            .textures = {{.index = 0, .texture = vis}, {.index = 1, .texture = depth}},
                        },
                        Dispatch{
                            .entry = "flare_layer",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = layer_buf}, {.index = 1, .buffer = origin}},
                            .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = table}, {.index = 2, .texture = vis}},
                        },
                    };
                };
                return Workload{
                    .frames = {frame(occ_buf_a, layer_buf_a, depth_a), frame(occ_buf_b, layer_buf_b, depth_b)},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes,
                    .complexity = extent.pixels() * static_cast<std::size_t>(ghosts),
                };
            });
    });
}

[[gnu::aligned(128)]] auto rays_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        const Anchor_parameters anchor = default_anchor(extent);
        const Ray_occlusion occ_p{.anchor = anchor};
        const Ray_march march_p{.anchor = anchor, .seed = default_seed(0U), .reach = 0.65F, .jitter = 0.5F, .gain = 1.1F};
        return joined(uploaded_value(harness, occ_p),
            uploaded_value(harness, march_p),
            uploaded_value(harness, rasm_metal_grid_origin{}),
            texel_of(harness, {1.0F, 0.92F, 0.78F, 1.0F}),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U),
            image_of(harness, extent, 0U, Content::depth))
            .transform([&](const auto& held) {
                const auto& [occ_buf, march_buf, origin, tint, occluded, output, light_a, light_b, depth] = held;
                const auto frame = [&](id<MTLTexture> light) -> std::vector<std::variant<Dispatch, test::metal::Fill, test::metal::Copy, test::metal::Render_pass>> {
                    return {
                        Dispatch{
                            .entry = "ray_occlusion",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = occ_buf}},
                            .textures = {{.index = 0, .texture = occluded}, {.index = 1, .texture = light}, {.index = 2, .texture = depth}},
                        },
                        Dispatch{
                            .entry = "ray_march",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = march_buf}, {.index = 1, .buffer = origin}},
                            .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = occluded}, {.index = 2, .texture = tint}},
                        },
                    };
                };
                return Workload{
                    .frames = {frame(light_a), frame(light_b)},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes * 5U,
                    .complexity = extent.pixels(),
                };
            });
    });
}

[[gnu::aligned(128)]] auto kuwahara_quadrants_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(uploaded_value(harness, Kuwahara_quadrants_parameters{.reach = quadrant_reach}),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U),
            image_of(harness, extent, 2U),
            image_of(harness, extent, 3U))
            .transform([&](const auto& held) {
                const auto& [settings, output, first_means, second_means, first_squares, second_squares] = held;
                const auto frame = [&](id<MTLTexture> means, id<MTLTexture> squares) {
                    return Dispatch{
                        .entry = "kuwahara_quadrants",
                        .grid = extent.size(),
                        .buffers = {{.index = 0, .buffer = settings}},
                        .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = means}, {.index = 2, .texture = squares}},
                    };
                };
                return Workload{
                    .frames = {{frame(first_means, first_squares)}, {frame(second_means, second_squares)}},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes * 3U,
                    .complexity = extent.pixels(),
                };
            });
    });
}

[[gnu::aligned(128)]] auto kuwahara_sectors_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, bool parameterized) -> void {
    const Extent extent = extent_of(state);
    const Kuwahara_sectors_parameters settings =
        parameterized ? Kuwahara_sectors_parameters{.radius = static_cast<float>(state.range(2)), .sharpness = 8.0F, .eccentricity = 1.0F} : default_sector_settings;
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(uploaded_value(harness, settings),
            uploaded_value(harness, rasm_metal_grid_origin{}),
            uploaded_value(harness, centered(3U)),
            uploaded(harness, scharr_gradients),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U))
            .and_then([&](const auto& held) -> std::expected<Workload, Compute_error> {
                const auto& [sector_buf, origin, window, gradients, output, first_structure, second_structure, first, second] = held;
                const auto tensor = [&](id<MTLTexture> source, id<MTLTexture> structure) {
                    return Dispatch{
                        .entry = "convolution_tensor_tiled",
                        .grid = extent.size(),
                        .buffers = {{.index = 0, .buffer = window}, {.index = 1, .buffer = origin}, {.index = 2, .buffer = gradients}},
                        .textures = {{.index = 0, .texture = structure}, {.index = 1, .texture = source}},
                        .threadgroup = tile_group,
                    };
                };
                const auto frame = [&](id<MTLTexture> source, id<MTLTexture> structure) {
                    return Dispatch{
                        .entry = "kuwahara_sectors",
                        .grid = extent.size(),
                        .buffers = {{.index = 0, .buffer = sector_buf}, {.index = 1, .buffer = origin}},
                        .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = source}, {.index = 2, .texture = structure}},
                    };
                };
                const std::array<std::variant<Dispatch, test::metal::Fill, test::metal::Copy, test::metal::Render_pass>, 2> structures{
                    tensor(first, first_structure),
                    tensor(second, second_structure),
                };
                return harness.run(structures).transform([&](const test::metal::Commit_timing&) {
                    return Workload{
                        .frames = {{frame(first, first_structure)}, {frame(second, second_structure)}},
                        .output = output,
                        .pixels = extent.pixels(),
                        .bytes = extent.pixels() * texel_bytes * 3U,
                        .complexity = extent.pixels(),
                    };
                });
            });
    });
}

[[gnu::aligned(128)]] auto box_moments_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const auto reach = static_cast<std::int32_t>(state.range(2));
    run_workload(state, context, [&](const Compute_harness& harness) {
        const Box_moments_parameters horiz_p{.reach = reach, .across = 1, .down = 0, .square_values = 1U};
        const Box_moments_parameters vert_p{.reach = reach, .across = 0, .down = 1, .square_values = 0U};
        return joined(uploaded_value(harness, horiz_p),
            uploaded_value(harness, vert_p),
            uploaded_value(harness, rasm_metal_grid_origin{}),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U))
            .transform([&](const auto& held) {
                const auto& [hbuf, vbuf, origin, mid_mean, mid_sq, out_mean, out_sq, first, second] = held;
                const auto frame = [&](id<MTLTexture> input) -> std::vector<std::variant<Dispatch, test::metal::Fill, test::metal::Copy, test::metal::Render_pass>> {
                    return {
                        Dispatch{
                            .entry = "box_moments",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = hbuf}, {.index = 1, .buffer = origin}},
                            .textures = {{.index = 0, .texture = mid_mean}, {.index = 1, .texture = mid_sq}, {.index = 2, .texture = input}, {.index = 3, .texture = input}},
                        },
                        Dispatch{
                            .entry = "box_moments",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = vbuf}, {.index = 1, .buffer = origin}},
                            .textures = {{.index = 0, .texture = out_mean}, {.index = 1, .texture = out_sq}, {.index = 2, .texture = mid_mean}, {.index = 3, .texture = mid_sq}},
                        },
                    };
                };
                return Workload{
                    .frames = {frame(first), frame(second)},
                    .output = out_mean,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes * 7U,
                    .complexity = extent.pixels() * static_cast<std::size_t>(reach),
                };
            });
    });
}

[[gnu::aligned(128)]] auto outlines_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, Outline_mode mode) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        const Outlines_parameters out_p{
            .alignment = 0.0F,
            .first = 1U,
            .pixels = 2.0F,
            .has_taper = 0U,
            .near = 1.0F,
            .has_world = 0U,
            .meters = 0.05F,
            .camera = default_camera(extent),
        };
        const std::array<Jump_flood, 4> jfa_steps{Jump_flood{.step = 8}, Jump_flood{.step = 4}, Jump_flood{.step = 2}, Jump_flood{.step = 1}};
        return joined(uploaded_value(harness, Outlines_silhouette_parameters{.first = 1U, .step_squared = 0.02F, .orthographic = 0U}),
            uploaded_value(harness, Outlines_identity_parameters{.first = 1U}),
            uploaded_value(harness, Outlines_crease_parameters{.first = 0U, .cosine = 0.85F}),
            uploaded_value(harness, Outline_claim{.first = 1U}),
            uploaded_value(harness, out_p),
            uploaded(harness, jfa_steps),
            uploaded_value(harness, rasm_metal_grid_origin{}),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            texel_of(harness, {0.1F, 0.1F, 0.12F, 1.0F}),
            ramp_of(harness, 8U, 0U),
            image_of(harness, extent, 0U, Content::depth),
            image_of(harness, extent, 1U, Content::depth),
            image_of(harness, extent, 0U, Content::normals),
            image_of(harness, extent, 1U, Content::normals),
            image_of(harness, extent, 0U, Content::identities),
            image_of(harness, extent, 1U, Content::identities))
            .transform([&](const auto& held) {
                const auto& [sil_p, id_p, crease_p, claim_p, resolve_p, jfa_buf, origin, marks_a, marks_b, claims, jfa_a, jfa_b, ink, taper, depth_a, depth_b, normals_a, normals_b, ids_a, ids_b] =
                    held;
                const auto frame =
                    [&](id<MTLTexture> depth, id<MTLTexture> normals, id<MTLTexture> ids) -> std::vector<std::variant<Dispatch, test::metal::Fill, test::metal::Copy, test::metal::Render_pass>> {
                    return mode == Outline_mode::silhouette
                               ? std::vector<std::variant<Dispatch, test::metal::Fill, test::metal::Copy, test::metal::Render_pass>>{
                                     Dispatch{
                                         .entry = "outlines_silhouette",
                                         .grid = extent.size(),
                                         .buffers = {{.index = 0, .buffer = sil_p}, {.index = 1, .buffer = origin}},
                                         .textures = {{.index = 0, .texture = marks_a}, {.index = 1, .texture = depth}, {.index = 2, .texture = depth}, {.index = 3, .texture = marks_b}},
                                     },
                                 }
                               : std::vector<std::variant<Dispatch, test::metal::Fill, test::metal::Copy, test::metal::Render_pass>>{
                                     Dispatch{.entry = "outlines_identity", .grid = extent.size(), .buffers = {{.index = 0, .buffer = id_p}}, .textures = {{.index = 0, .texture = marks_a}, {.index = 1, .texture = ids}, {.index = 2, .texture = depth}, {.index = 3, .texture = marks_b}}},
                                     Dispatch{.entry = "outlines_crease", .grid = extent.size(), .buffers = {{.index = 0, .buffer = crease_p}}, .textures = {{.index = 0, .texture = marks_b}, {.index = 1, .texture = normals}, {.index = 2, .texture = depth}, {.index = 3, .texture = marks_a}}},
                                     Dispatch{.entry = "outline_claim", .grid = extent.size(), .buffers = {{.index = 0, .buffer = claim_p}}, .textures = {{.index = 0, .texture = claims}, {.index = 1, .texture = marks_b}, {.index = 2, .texture = marks_a}}},
                                     Dispatch{.entry = "outline_seeds", .grid = extent.size(), .textures = {{.index = 0, .texture = jfa_a}, {.index = 1, .texture = claims}}},
                                     Dispatch{.entry = "jump_flood", .grid = extent.size(), .buffers = {{.index = 0, .buffer = jfa_buf, .offset = 0U}}, .textures = {{.index = 0, .texture = jfa_b}, {.index = 1, .texture = jfa_a}}},
                                     Dispatch{.entry = "jump_flood", .grid = extent.size(), .buffers = {{.index = 0, .buffer = jfa_buf, .offset = sizeof(Jump_flood)}}, .textures = {{.index = 0, .texture = jfa_a}, {.index = 1, .texture = jfa_b}}},
                                     Dispatch{.entry = "jump_flood", .grid = extent.size(), .buffers = {{.index = 0, .buffer = jfa_buf, .offset = 2U * sizeof(Jump_flood)}}, .textures = {{.index = 0, .texture = jfa_b}, {.index = 1, .texture = jfa_a}}},
                                     Dispatch{.entry = "jump_flood", .grid = extent.size(), .buffers = {{.index = 0, .buffer = jfa_buf, .offset = 3U * sizeof(Jump_flood)}}, .textures = {{.index = 0, .texture = jfa_a}, {.index = 1, .texture = jfa_b}}},
                                     Dispatch{
                                         .entry = "outlines",
                                         .grid = extent.size(),
                                         .buffers = {{.index = 0, .buffer = resolve_p}},
                                         .textures = {{.index = 0, .texture = marks_a}, {.index = 1, .texture = jfa_a}, {.index = 2, .texture = claims}, {.index = 3, .texture = ink}, {.index = 4, .texture = taper}, {.index = 5, .texture = marks_b}},
                                     },
                                 };
                };
                return Workload{
                    .frames = {frame(depth_a, normals_a, ids_a), frame(depth_b, normals_b, ids_b)},
                    .output = marks_a,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes * (mode == Outline_mode::identity_crease_jfa ? 14U : 4U),
                    .complexity = extent.pixels(),
                };
            });
    });
}

[[gnu::aligned(128)]] auto local_tone_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const auto slices = static_cast<std::int32_t>(state.range(2));
    const Extent coarse{.width = std::max(1U, extent.width / 16U), .height = std::max(1U, extent.height / 16U)};
    const auto slice_count = static_cast<std::size_t>(std::max(2, (slices + 1) / 2));
    run_workload(state, context, [&](const Compute_harness& harness) {
        const Tone_stops stop_p{.density = 1.0F, .slices = slices};
        const Local_tone_parameters tone_p{.highlights = 0.85F, .shadows = 1.15F, .detail = 1.1F, .scale = 1.0F / 16.0F, .pivot = 0.0F};
        const auto slab_data =
            std::views::indices(coarse.pixels() * slice_count) | std::views::transform([](std::size_t) { return std::array{0.25F, 1.0F, 0.35F, 1.0F}; }) | std::ranges::to<std::vector>();
        return joined(uploaded_value(harness, stop_p),
            uploaded_value(harness, tone_p),
            harness.texture_array(coarse.size(), slice_count, MTLPixelFormatRGBA32Float, sampled_usage, std::as_bytes(std::span{slab_data})),
            image_of(harness, coarse, 0U),
            texel_of(harness, {-4.0F, 0.0F, 0.0F, 1.0F}),
            r32_plane_of(harness, extent, 0U, 4.0F),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, {.width = 16U, .height = 16U}, MTLPixelFormatR32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U))
            .transform([&](const auto& held) {
                const auto& [stop_buf, tone_buf, slabs, cells, range_tex, levels, stops, output, exp_tex, first, second] = held;
                const auto frame = [&](id<MTLTexture> source) -> std::vector<std::variant<Dispatch, test::metal::Fill, test::metal::Copy, test::metal::Render_pass>> {
                    return {
                        Dispatch{.entry = "exposure_half", .grid = MTLSizeMake(16U, 16U, 1U), .textures = {{.index = 0, .texture = exp_tex}, {.index = 1, .texture = range_tex}}},
                        Dispatch{
                            .entry = "tone_stops",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = stop_buf}},
                            .textures = {{.index = 0, .texture = stops}, {.index = 1, .texture = source}, {.index = 2, .texture = levels}, {.index = 3, .texture = exp_tex}},
                        },
                        Dispatch{
                            .entry = "local_tone",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = tone_buf}},
                            .textures =
                                {{.index = 0, .texture = output}, {.index = 1, .texture = source}, {.index = 2, .texture = stops}, {.index = 3, .texture = slabs}, {.index = 4, .texture = cells}},
                        },
                    };
                };
                return Workload{
                    .frames = {frame(first), frame(second)},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * (texel_bytes * 5U + sizeof(float)),
                    .complexity = extent.pixels() * static_cast<std::size_t>(slices),
                };
            });
    });
}

[[gnu::aligned(128)]] auto warped_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, Warp_kind kind) -> void {
    const Extent extent = extent_of(state);
    const auto samples = static_cast<std::uint32_t>(state.range(2));
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(texel_of(harness, {-1.0F, -1.0F, 1.0F, 1.0F}),
            uploaded_value(harness, rasm_metal_grid_origin{}),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U))
            .and_then([&](const auto& held) -> std::expected<Workload, Compute_error> {
                const auto& [window_tex, origin, output, first, second] = held;
                const auto map_bytes = warp_map_record(kind, extent, window_tex);
                const auto sample_records = std::views::indices(samples)
                                            | std::views::transform([&](std::uint32_t) { return record_bytes(Warp_sample_parameters{.gains = {1.0F, 1.0F, 1.0F, 1.0F}}, map_bytes); })
                                            | std::ranges::to<std::vector>();
                const auto full_payload = record_bytes(Warped_parameters{.samples = samples}, concat_records(sample_records));
                const auto bytes_no_header = std::span{full_payload}.subspan(sizeof(rasm_metal_step_header));
                return uploaded(harness, bytes_no_header).transform([&](id<MTLBuffer> step_buf) {
                    const auto frame = [&](id<MTLTexture> source) {
                        return Dispatch{
                            .entry = "warped",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = step_buf}, {.index = 1, .buffer = origin}},
                            .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = source}},
                            .indirect_resources = {window_tex},
                        };
                    };
                    return Workload{
                        .frames = {{frame(first)}, {frame(second)}},
                        .output = output,
                        .pixels = extent.pixels(),
                        .bytes = extent.pixels() * texel_bytes * (1U + samples),
                        .complexity = extent.pixels() * samples,
                    };
                });
            });
    });
}

[[gnu::aligned(128)]] auto st_map_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(texel_of(harness, {-1.0F, -1.0F, 1.0F, 1.0F}), uploaded_value(harness, rasm_metal_grid_origin{}), plane_of(harness, extent, MTLPixelFormatRGBA32Float))
            .and_then([&](const auto& held) -> std::expected<Workload, Compute_error> {
                const auto& [window_tex, origin, output] = held;
                const auto wrap_maps = [](std::span<const std::byte> inner) -> std::vector<std::byte> {
                    const rasm_metal_step_header hdr{.stride = static_cast<std::uint32_t>(sizeof(rasm_metal_step_header) + inner.size()), .reserved = {0U, 0U, 0U}};
                    const auto hdr_bytes = std::bit_cast<std::array<std::byte, sizeof(hdr)>>(hdr);
                    const std::array parts{std::vector<std::byte>{hdr_bytes.begin(), hdr_bytes.end()}, std::vector<std::byte>{inner.begin(), inner.end()}};
                    return concat_records(parts);
                };
                const auto map_a = record_bytes(St_map_parameters{.width = extent.width, .height = extent.height}, wrap_maps(warp_map_record(Warp_kind::displacement_twirl, extent, window_tex)));
                const auto map_b = record_bytes(St_map_parameters{.width = extent.width, .height = extent.height}, wrap_maps(warp_map_record(Warp_kind::planar, extent, window_tex)));
                return joined(uploaded(harness, std::span{map_a}.subspan(sizeof(rasm_metal_step_header))), uploaded(harness, std::span{map_b}.subspan(sizeof(rasm_metal_step_header))))
                    .transform([&](const auto& bufs) {
                        const auto& [buf_a, buf_b] = bufs;
                        const auto frame = [&](id<MTLBuffer> step_buf) {
                            return Dispatch{
                                .entry = "st_map",
                                .grid = extent.size(),
                                .buffers = {{.index = 0, .buffer = step_buf}, {.index = 1, .buffer = origin}},
                                .textures = {{.index = 0, .texture = output}},
                                .indirect_resources = {window_tex},
                            };
                        };
                        return Workload{
                            .frames = {{frame(buf_a)}, {frame(buf_b)}},
                            .output = output,
                            .pixels = extent.pixels(),
                            .bytes = extent.pixels() * texel_bytes,
                            .complexity = extent.pixels(),
                        };
                    });
            });
    });
}

[[gnu::aligned(128)]] auto fitted_edges_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    const Extent edge_ext{.width = std::max(extent.width, extent.height), .height = 4U};
    run_workload(state, context, [&](const Compute_harness& harness) {
        rasm_metal_projection_parameters lens_a = default_projection(extent);
        lens_a.has_distortion = 1U;
        rasm_metal_projection_parameters lens_b = lens_a;
        lens_b.distortion.k1 = -0.14F;
        return joined(uploaded_value(harness, Fitted_edges{.lens = lens_a}), uploaded_value(harness, Fitted_edges{.lens = lens_b}), plane_of(harness, edge_ext, MTLPixelFormatRGBA32Float))
            .transform([&](const auto& held) {
                const auto& [buf_a, buf_b, output] = held;
                const auto frame = [&](id<MTLBuffer> settings) {
                    return Dispatch{.entry = "fitted_edges", .grid = edge_ext.size(), .buffers = {{.index = 0, .buffer = settings}}, .textures = {{.index = 0, .texture = output}}};
                };
                return Workload{
                    .frames = {{frame(buf_a)}, {frame(buf_b)}},
                    .output = output,
                    .pixels = edge_ext.pixels(),
                    .bytes = edge_ext.pixels() * texel_bytes,
                    .complexity = edge_ext.pixels(),
                };
            });
    });
}

[[gnu::aligned(128)]] auto optics_stitchables_grade_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(image_of(harness, extent, 2U),
            image_of(harness, extent, 3U),
            texel_of(harness, {0.02F, 0.02F, 0.03F, 1.0F}),
            uploaded_value(harness, rasm_metal_grid_origin{}),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U))
            .and_then([&](const auto& held) -> std::expected<Workload, Compute_error> {
                const auto& [laplacian, rise, vignette_col, origin, output, first, second] = held;
                const Bright_pass_parameters bright_p{.threshold = 0.75F, .knee = 0.25F};
                const Sharpen_parameters sharpen_p{.laplacian = table_handle(laplacian), .rise = table_handle(rise), .amount = 0.65F, .scale = 1.2F};
                const Pull_illumination_parameters illum_p{.color = table_handle(vignette_col), .lens = default_projection(extent), .alpha = 0.35F};
                const Pull_coverage_parameters cov_p{.color = table_handle(vignette_col), .program = {.count = 3U, .depth = 2U}, .alpha = 0.3F, .band = 12.0F};
                const std::array parts{record_bytes(bright_p), record_bytes(sharpen_p), record_bytes(illum_p), record_bytes(cov_p, field_program_bytes(3U))};
                return uploaded(harness, concat_records(parts)).transform([&](id<MTLBuffer> steps_buf) {
                    const auto frame = [&](id<MTLTexture> source) {
                        return Dispatch{
                            .entry = "color_program",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = steps_buf}, {.index = 1, .buffer = origin}},
                            .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = source}},
                            .indirect_resources = {laplacian, rise, vignette_col},
                            .stitched = Stitched_graph{.function_name = "color_run", .steps = {"bright_pass", "sharpen", "pull_illumination", "pull_coverage"}},
                        };
                    };
                    return Workload{
                        .frames = {{frame(first)}, {frame(second)}},
                        .output = output,
                        .pixels = extent.pixels(),
                        .bytes = extent.pixels() * texel_bytes * 4U,
                        .complexity = extent.pixels(),
                    };
                });
            });
    });
}

[[gnu::aligned(128)]] auto optics_stitchables_edge_bokeh_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        const Edge_source_luma_parameters luma_p{.luminance = rec709_luminance};
        const Bokeh_depth_parameters bokeh_p{.focus_distance = 0.65F, .focus_distance_residual = 0.0F, .radius_scale = 12.0F, .cap = 48.0F};
        const std::array parts{empty_record_bytes(), empty_record_bytes(), empty_record_bytes(), record_bytes(luma_p), empty_record_bytes(), record_bytes(bokeh_p)};
        return joined(uploaded(harness, concat_records(parts)),
            uploaded_value(harness, rasm_metal_grid_origin{}),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U))
            .transform([&](const auto& held) {
                const auto& [steps_buf, origin, output, first, second] = held;
                const auto frame = [&](id<MTLTexture> source) {
                    return Dispatch{
                        .entry = "color_program",
                        .grid = extent.size(),
                        .buffers = {{.index = 0, .buffer = steps_buf}, {.index = 1, .buffer = origin}},
                        .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = source}},
                        .stitched =
                            Stitched_graph{
                                .function_name = "color_run",
                                .steps = {"edge_source_hue", "edge_source_saturation", "edge_source_value", "edge_source_luma", "edge_source_alpha", "bokeh_depth"},
                            },
                    };
                };
                return Workload{
                    .frames = {{frame(first)}, {frame(second)}},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes * 2U,
                    .complexity = extent.pixels(),
                };
            });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_optics(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    std::ranges::for_each(convolution_rows, [&](const Convolution_row& row) { sized(*benchmark::RegisterBenchmark(std::string{row.name}, convolution_case, context, row)); });
    sized(*benchmark::RegisterBenchmark("imaging/optics/convolution_tensor_tiled", convolution_tensor_case, context));
    sized_with_param(*benchmark::RegisterBenchmark("imaging/optics/convolution_edges_tiled", convolution_edges_case, context), "filters", edge_filter_counts);
    sized_with_param(*benchmark::RegisterBenchmark("imaging/bloom", bloom_case, context, false, Commit_mode::unmeasured), "levels", bloom_levels);
    sized(*benchmark::RegisterBenchmark("imaging/heap/bloom", bloom_case, context, true, Commit_mode::unmeasured), std::span{resolutions}.first<2U>());
    sized(*benchmark::RegisterBenchmark("imaging/pass_timing/bloom", bloom_case, context, false, Commit_mode::pass_timestamps), std::span{resolutions}.first<2U>());
    sized_with_param(*benchmark::RegisterBenchmark("imaging/optics/ghosts", ghosts_case, context), "passes", ghost_pass_counts);
    sized(*benchmark::RegisterBenchmark("imaging/optics/spread_veiling", spread_veiling_case, context));
    sized_with_param(*benchmark::RegisterBenchmark("imaging/bokeh_gather", bokeh_gather_case, context), "radius", bokeh_radii_values, full_hd_only);
    sized(*benchmark::RegisterBenchmark("imaging/optics/bokeh_prep", bokeh_prep_case, context));
    sized(*benchmark::RegisterBenchmark("imaging/optics/spread_bokeh", spread_bokeh_case, context));
    sized_with_param(*benchmark::RegisterBenchmark("imaging/optics/diffraction", diffraction_case, context), "bands", diffraction_band_counts);
    sized(*benchmark::RegisterBenchmark("imaging/optics/spectral_gain", spectral_gain_case, context));
    sized(*benchmark::RegisterBenchmark("imaging/optics/edges_pipeline", edges_pipeline_case, context));
    sized_with_param(*benchmark::RegisterBenchmark("imaging/optics/flare", flare_case, context), "ghosts", flare_ghost_counts);
    sized(*benchmark::RegisterBenchmark("imaging/optics/rays", rays_case, context));
    sized(*benchmark::RegisterBenchmark("imaging/kuwahara/quadrants", kuwahara_quadrants_case, context));
    sized(*benchmark::RegisterBenchmark("imaging/kuwahara/sectors", kuwahara_sectors_case, context, false));
    sized_with_param(*benchmark::RegisterBenchmark("imaging/optics/kuwahara_sectors_radius", kuwahara_sectors_case, context, true), "radius", kuwahara_radii, full_hd_only);
    sized_with_param(*benchmark::RegisterBenchmark("imaging/optics/box_moments", box_moments_case, context), "reach", box_reaches);
    std::ranges::for_each(outline_rows, [&](const Outline_row& row) { sized(*benchmark::RegisterBenchmark(std::string{row.name}, outlines_case, context, row.mode)); });
    sized_with_param(*benchmark::RegisterBenchmark("imaging/optics/local_tone", local_tone_case, context), "slices", tone_slice_counts);
    std::ranges::for_each(
        warp_rows, [&](const Warp_row& row) { sized_with_param(*benchmark::RegisterBenchmark(std::string{row.name}, warped_case, context, row.kind), "samples", warp_sample_counts); });
    sized(*benchmark::RegisterBenchmark("imaging/optics/st_map", st_map_case, context));
    sized(*benchmark::RegisterBenchmark("imaging/optics/fitted_edges", fitted_edges_case, context));
    sized(*benchmark::RegisterBenchmark("imaging/optics/stitchables/grade_sharpen_vignette", optics_stitchables_grade_case, context));
    sized(*benchmark::RegisterBenchmark("imaging/optics/stitchables/edge_sources_bokeh", optics_stitchables_edge_bokeh_case, context));
}

}
