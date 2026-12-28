#import <Metal/Metal.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "bench/runner.hpp"
#include "metal/compute.hpp"
#include "metal/runner.hpp"
#include "surfaces.hpp"

extern "C" {
#include "graphics/imaging/print/inks.h"
#include "graphics/imaging/print/paper.h"
#include "graphics/imaging/print/presets.h"
#include "graphics/imaging/print/processes.h"
}

namespace bench::imaging {

namespace {

using test::metal::Compute_error;
using test::metal::Compute_harness;
using test::metal::Dispatch;
using test::metal::Step;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array<std::int64_t, 3> plate_counts{4, 12, 32};
constexpr std::array<std::int64_t, 3> fold_counts{0, 3, 24};
constexpr std::array sides{3U, 5U, 9U, 17U, 33U};

// --- [FIXTURES] ------------------------------------------------------------------------

auto job_bytes(std::uint32_t count, float compensation) -> std::vector<std::byte> {
    auto process = print_proof_offset.process;
    process.count = count;
    process.texel_size = 5.0e-5F;
    process.separation.gain_compensation = compensation;
    const auto plates = std::views::indices(std::size_t{count})
                        | std::views::transform([](std::size_t index) static { return print_proof_offset_plates[index % std::size(print_proof_offset_plates)]; })
                        | std::ranges::to<std::vector>();
    auto bytes = std::as_bytes(std::span{&process, 1U}) | std::ranges::to<std::vector>();
    bytes.append_range(std::as_bytes(std::span{plates}));
    return bytes;
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto separation_table(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const auto count = static_cast<std::uint32_t>(state.range(2));
    const auto planes = (count + 3U) / 4U;
    const auto table_of = [&](std::size_t level) { return plane_of(harness, {.width = sides[level] * sides[level], .height = sides[level] * planes}, MTLPixelFormatRGBA32Float); };
    return lift(
        [&](id<MTLTexture> inks, id<MTLTexture> first, id<MTLTexture> second, id<MTLTexture> third, id<MTLTexture> fourth, id<MTLTexture> last, id<MTLBuffer> even, id<MTLBuffer> odd) {
            const std::array tables{first, second, third, fourth, last};
            return workload_of(last, std::array{even, odd}, [&](id<MTLBuffer> job) {
                std::vector<Step> steps{kernel({.entry = "imaging_ink_table"}, {.width = ink_table_width, .height = count}, inks, {}, {job})};
                std::ranges::for_each(std::views::indices(tables.size()), [&](std::size_t level) {
                    const id<MTLTexture> coarser = level > 0U ? tables[level - 1U] : nil;
                    steps.emplace_back(Dispatch{
                        .entry = "imaging_separation_table",
                        .grid = MTLSizeMake(tables[level].width, tables[level].height, 1U),
                        .buffers = {{.index = 0U, .buffer = job}},
                        .textures = {{.index = 0U, .texture = tables[level]}, {.index = 1U, .texture = inks}, {.index = 2U, .texture = coarser}}
                    });
                });
                return steps;
            });
        },
        plane_of(harness, {.width = ink_table_width, .height = count}, MTLPixelFormatRGBA32Float),
        table_of(0U),
        table_of(1U),
        table_of(2U),
        table_of(3U),
        table_of(4U),
        harness.upload(job_bytes(count, 1.0F)),
        harness.upload(job_bytes(count, 0.9F)));
}

auto sheet_form(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const auto extent = extent_of(state);
    const auto sheet_bytes = [&](std::int32_t seed) {
        const Paper_sheet sheet{
            .size = {0.21F, 0.297F},
            .fold_count = static_cast<std::uint32_t>(state.range(2)),
            .seed = {.seed = seed},
            .crushing = {.size = 0.055F, .ratio = 0.62F, .count = 6U, .slope = 0.085F, .evenness = 0.15F, .patch = 0.1F, .width = 2.0e-4F, .wear = 0.35F, .seed = 5U}
        };
        const std::vector folds(
            sheet.fold_count, Sheet_crease{.from = {-0.5F, 0.0F}, .to = {0.5F, 0.02F}, .angle = 0.22F, .radius = 1.8e-4F, .wear = 0.55F, .band = 7.0e-4F, .crossing = sheet_crossing_turning});
        auto bytes = std::as_bytes(std::span{&sheet, 1U}) | std::ranges::to<std::vector>();
        bytes.append_range(std::as_bytes(std::span{folds}));
        return bytes;
    };
    return lift(
        [&](id<MTLTexture> form, id<MTLTexture> place, id<MTLTexture> stain, id<MTLTexture> paths, id<MTLBuffer> process, id<MTLBuffer> even, id<MTLBuffer> odd) {
            return workload_of(form, std::array{even, odd}, [&](id<MTLBuffer> sheet) {
                return std::vector<Step>{Dispatch{
                    .entry = "imaging_sheet_form",
                    .grid = MTLSizeMake(extent.width, extent.height, 1U),
                    .buffers = {{.index = 0U, .buffer = process}, {.index = 2U, .buffer = sheet}},
                    .textures = {{.index = 0U, .texture = form}, {.index = 1U, .texture = place}, {.index = 2U, .texture = stain}, {.index = 3U, .texture = paths}}
                }};
            });
        },
        plane_of(harness, extent, MTLPixelFormatRGBA32Float),
        plane_of(harness, extent, MTLPixelFormatRGBA32Float),
        plane_of(harness, extent, MTLPixelFormatRGBA16Float),
        texel_of(harness, {}),
        harness.upload(job_bytes(4U, 1.0F)),
        harness.upload(sheet_bytes(1)),
        harness.upload(sheet_bytes(2)));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_print(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    sized(*benchmark::RegisterBenchmark("imaging/print/separation_table", workload_case<decltype(&separation_table)>, context, &separation_table),
        full_hd_only,
        Parameter{.name = "plates", .values = plate_counts});
    sized(*benchmark::RegisterBenchmark("imaging/print/sheet_form", workload_case<decltype(&sheet_form)>, context, &sheet_form), full_hd_only, Parameter{.name = "folds", .values = fold_counts});
}

}
