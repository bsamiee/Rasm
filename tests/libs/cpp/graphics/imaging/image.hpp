#pragma once

#include <array>
#include <cstddef>
#include <expected>
#include <format>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "metal/compute_harness.hpp"

extern "C" {
#include "graphics/shading/primitives.h"
}

namespace imaging {

using test::metal::checked;
using test::metal::Compute_harness;
using test::metal::Step;
using test::metal::Stitched_graph;

// --- [MODELS] --------------------------------------------------------------------------

template <typename Parameters>
struct alignas(sizeof(metal_step_header)) Instruction {
    metal_step_header header;
    Parameters parameters;
};

// --- [SERVICES] ------------------------------------------------------------------------

struct Image {
    Compute_harness gpu = checked(Compute_harness::open(TEST_METALLIB));
    MTLSize extent{};

    auto plane(std::span<const std::array<float, 4>> samples, NSUInteger width) const -> id<MTLTexture> {
        const auto complete = width != 0 && !samples.empty() && samples.size() % width == 0;
        return checked(complete ? gpu.texture(MTLSizeMake(width, samples.size() / width, 1), MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead, std::as_bytes(samples))
                                : std::unexpected{test::metal::Compute_error{
                                      .kind = test::metal::Compute_failure::texture, .detail = std::format("Expected complete rows, with {} pixels and width {}", samples.size(), width)}});
    }

    template <typename Parameters>
    auto color_program(std::string function, const Parameters& parameters, std::span<const std::array<float, 4>> input, std::vector<id<MTLAllocation>> reads = {}) const
        -> std::vector<std::array<float, 4>> {
        static_assert(offsetof(Instruction<Parameters>, parameters) == sizeof(metal_step_header));
        const Instruction<Parameters> step{.header = {.stride = sizeof(Instruction<Parameters>), .reserved = {}}, .parameters = parameters};
        return test::metal::rgba32f_pass(gpu,
            {.entry = "color_program",
                .grid = extent,
                .buffers = {{.index = 0, .buffer = checked(gpu.upload(std::array{step}))}, {.index = 1, .buffer = checked(gpu.upload(std::array{metal_grid_origin{}}))}},
                .textures = {{.index = 1, .texture = plane(input, extent.width)}},
                .indirect_resources = std::move(reads),
                .stitched = Stitched_graph{.function_name = "color_run", .steps = {std::move(function)}}});
    }
};

}
