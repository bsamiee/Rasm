#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/fourier.h"
#include "graphics/shading/numerics/grid.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "graphics/simulation/domain.h"
#include "poisson.hxx"

// --- [VALUES] --------------------------------------------------------------------------

constant uint pressure_axis [[function_constant(pressure_constant_axis)]];
constant uint pressure_cells [[function_constant(pressure_constant_cells)]];
constant uint pressure_forward [[function_constant(pressure_constant_forward)]];
constant uint pressure_inverse [[function_constant(pressure_constant_inverse)]];

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Spectral_axis {
    uint cells;
    bool joined;
    bool below;
    bool above;

    static auto of(const Grid grid, const uint axis, const uint cells) -> Spectral_axis { return {cells, grid.joined[axis], grid.open_below[axis], grid.open_above[axis]}; }

    auto mixed() const -> bool { return !joined && below != above; }

    auto turned() const -> bool { return !joined && below; }

    auto line() const -> uint { return mixed() ? 2U * cells : cells; }

    auto rate(const uint order, const float spacing) const -> float {
        const float index = joined ? 2.0F * float(order) : mixed() ? float(order) + 0.5F : float(order) + float(turned());
        const float swing = 2.0F * metal::sin(0.5F * M_PI_F * index / float(cells)) / spacing;
        return swing * swing;
    }

    auto alternated(const uint cell) const -> float { return turned() && !mixed() && (cell & 1U) != 0U ? -1.0F : 1.0F; }

    auto shuffled(const uint at) const -> uint { return joined ? at : 2U * at < line() ? 2U * at : 2U * (line() - at) - 1U; }

    auto landed(const uint at) const -> uint { return mixed() && turned() ? cells - 1U - shuffled(at) : shuffled(at); }

    auto placed(const uint order) const -> uint { return joined ? order : mixed() ? 2U * order + 1U : turned() ? cells - 1U - order : order; }

    template <typename Read>
    auto extended(const uint at, const Read read) const -> float4 {
        const auto folded = [&] {
            const uint cell = at < cells ? at : 2U * cells - 1U - at;
            return (at < cells ? 1.0F : -1.0F) * read(turned() ? cells - 1U - cell : cell);
        };
        return mixed() ? folded() : alternated(at) * read(at);
    }

    auto coefficient(const uint order, const Fourier_waves waves) const -> float4 {
        const uint place = placed(order);
        const float2 factor = 0.5F * (joined ? float2(1.0F) : bearing(-0.5F * M_PI_F * float(place) / float(line())));
        return complex_product(factor, waves(place)) + complex_product(conjugate(factor), waves((line() - place) % line()));
    }

    template <typename Coefficient>
    auto wave(const uint place, const Coefficient coefficient_at) const -> float4 {
        const uint size = line();
        const auto stored = [&](const uint at) {
            const bool present = at < size && !(mixed() && (at & 1U) == 0U);
            return present ? coefficient_at(mixed() ? at / 2U : placed(at)) : float4(0.0F);
        };
        const auto cosines = [&] {
            const float4 mirrored = place == 0U ? float4(0.0F) : stored(size - place);
            return complex_product(bearing(0.5F * M_PI_F * float(place) / float(size)), stored(place) - complex_product(float2(0.0F, 1.0F), mirrored));
        };
        return joined ? complex_product(float2(0.5F, -0.5F), stored(place)) + complex_product(float2(0.5F), stored((size - place) % size)) : cosines();
    }
};

struct Row_bundle {
    uint3 origin;
    uint3 along;
    uint3 across;
    uint3 cells;

    static auto of(const Grid grid, const uint index) -> Row_bundle {
        const uint first = pressure_axis == 0U ? 1U : 0U;
        const uint second = pressure_axis == 2U ? 1U : 2U;
        const uint3 across = uint3(axis_unit(first));
        const uint rows = (uint(grid.cells[first]) + 3U) / 4U;
        return {4U * (index % rows) * across + index / rows * uint3(axis_unit(second)), uint3(axis_unit(pressure_axis)), across, uint3(grid.cells)};
    }

    auto place(const uint at, const uint row) const -> uint3 { return origin + at * along + row * across; }

    template <typename Value>
    auto each_row(const uint at, const Value value) const -> float4 {
        const auto held = [&](const uint row) { return metal::all(place(at, row) < cells) ? value(place(at, row)) : 0.0F; };
        return {held(0U), held(1U), held(2U), held(3U)};
    }

    auto write(const metal::texture3d<float, metal::access::write> output, const uint at, const float4 value) const -> void {
        each(Steps<4U>(), [&](const uint row) { metal::all(place(at, row) < cells) ? output.write(float4(value[row]), place(at, row)) : void(); });
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void simulation_pressure_transform(metal::texture3d<float, metal::access::write> output [[texture(0)]],
    const metal::texture3d<float, metal::access::read> input [[texture(1)]],
    constant simulation_domain& domain [[buffer(0)]],
    threadgroup float4* const scratch [[threadgroup(0)]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint2 threads [[threads_per_grid]]) {
    const uint2 index = grid_index().xy;
    const Grid grid = grid_over(domain, input);
    const Spectral_axis axis = Spectral_axis::of(grid, pressure_axis, pressure_cells);
    const Row_bundle rows = Row_bundle::of(grid, index.y);
    const Fourier_line line{axis.line(), {index.x, threads.x}};
    const auto sampled = [&](const uint at) { return rows.each_row(at, [&](const uint3 cell) { return input.read(cell).r; }); };
    const auto response = [&](const uint3 cell) {
        return safe_div(-1.0F, metal::dot(along_axes([&](const uint along) { return Spectral_axis::of(grid, along, uint(grid.cells[along])).rate(cell[along], grid.spacing[along]); }), 1.0F));
    };
    const Fourier_waves waves = fold(Steps<2U>(pressure_forward + pressure_inverse), Fourier_line::storage(scratch, line.size, local.y), [&](const uint leg, const Fourier_waves held) {
        const bool onward = pressure_forward != 0U && leg == 0U;
        const auto coefficient = [&](const uint order) { return pressure_forward != 0U ? axis.coefficient(order, held) * rows.each_row(order, response) : sampled(order); };
        return line(held, onward ? 1.0F : -1.0F, [&](const uint at) { return onward ? axis.extended(axis.shuffled(at), sampled) : axis.wave(at, coefficient); });
    });
    each_share<pressure_longest_line>(line.size, line.worker, [&](const uint at) {
        const uint cell = pressure_inverse != 0U ? axis.landed(at) : at;
        const auto value = [&] { return pressure_inverse != 0U ? axis.alternated(cell) / float(line.size) * waves(at) : axis.coefficient(cell, waves); };
        cell < axis.cells ? rows.write(output, cell, value()) : void();
    });
}
