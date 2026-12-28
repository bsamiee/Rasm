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
#include "graphics/imaging/print/plates.h"
#include "graphics/imaging/print/processes.h"
#include "graphics/imaging/print/separations.h"
}

namespace bench::imaging {

namespace {

using test::metal::Compute_error;
using test::metal::Compute_harness;
using test::metal::Dispatch;
using test::metal::Step;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array<std::int64_t, 3> plate_counts{4, 12, 32};
constexpr std::array sides{3U, 5U, 9U, 17U, 33U};

// --- [FIXTURES] ------------------------------------------------------------------------

auto job_bytes(std::uint32_t count, float compensation) -> std::vector<std::byte> {
    auto process = print_process_offset;
    process.count = count;
    process.separation.gain_compensation = compensation;
    const auto plates = std::views::indices(std::size_t{count})
                        | std::views::transform([](std::size_t index) static { return print_plates_offset[index % std::size(print_plates_offset)]; })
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

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_print(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    sized(*benchmark::RegisterBenchmark("imaging/print/separation_table", workload_case<decltype(&separation_table)>, context, &separation_table),
        full_hd_only,
        Parameter{.name = "plates", .values = plate_counts});
}

}
