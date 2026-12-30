#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/fourier.h"
#include "graphics/shading/numerics/grid.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "graphics/simulation/domain.h"
#include "graphics/simulation/grids.h"

// --- [VALUES] --------------------------------------------------------------------------

constant uint pressure_axis [[function_constant(simulation_pressure_axis)]];
constant uint pressure_cells [[function_constant(simulation_pressure_cells)]];
constant uint pressure_forward [[function_constant(simulation_pressure_forward)]];
constant uint pressure_inverse [[function_constant(simulation_pressure_inverse)]];

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Spectral_axis {
    uint cells;
    bool joined;
    bool below;
    bool above;

    auto mixed() const -> bool { return below != above; }

    auto line() const -> uint { return mixed() ? 2U * cells : cells; }

    auto alternated(const uint cell) const -> float { return below && above && (cell & 1U) != 0U ? -1.0F : 1.0F; }

    auto shuffled(const uint at) const -> uint { return joined ? at : 2U * at < line() ? 2U * at : 2U * (line() - at) - 1U; }

    auto landed(const uint at) const -> uint { return below && !above ? cells - 1U - shuffled(at) : shuffled(at); }

    auto placed(const uint order) const -> uint { return mixed() ? 2U * order + 1U : below ? cells - 1U - order : order; }

    template <typename Read>
    auto extended(const uint at, const Read read) const -> float4 {
        const auto folded = [&] {
            const uint cell = metal::min(at, 2U * cells - 1U - at);
            return (at < cells ? 1.0F : -1.0F) * read(below ? cells - 1U - cell : cell);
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
        const auto stored = [&](const uint at) { return mixed() && (at & 1U) == 0U ? float4(0.0F) : coefficient_at(mixed() ? at / 2U : placed(at)); };
        const auto cosines = [&] {
            const float4 mirrored = place == 0U ? float4(0.0F) : stored(size - place);
            return complex_product(bearing(0.5F * M_PI_F * float(place) / float(size)), stored(place) - complex_product(float2(0.0F, 1.0F), mirrored));
        };
        return joined ? complex_product(float2(0.5F, -0.5F), stored(place)) + complex_product(float2(0.5F), stored((size - place) % size)) : cosines();
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void simulation_pressure_transform(metal::texture3d<float, metal::access::write> output [[texture(0)]],
    const metal::texture3d<float, metal::access::read> input [[texture(1)]],
    constant simulation_domain& domain [[buffer(0)]],
    threadgroup float4* const scratch [[threadgroup(0)]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint2 lanes [[threads_per_threadgroup]]) {
    const Grid grid = grid_over(domain, input);
    const Spectral_axis axis{pressure_cells, grid.joined[pressure_axis], grid.open_below[pressure_axis], grid.open_above[pressure_axis]};
    const Fourier_line line{axis.line(), {local.x, lanes.x}};
    const uint across = pressure_axis == 0U ? 1U : 0U;
    const uint down = pressure_axis == 2U ? 1U : 2U;
    const uint bundles = (uint(grid.cells[across]) + 3U) / 4U;
    const uint index = grid_index().y;
    const uint first = 4U * (index % bundles);
    const uint row = index / bundles;
    const Steps<4U> rows(uint(grid.cells[across]) - first);
    const auto place = [&](const uint at, const uint lane) { return at * uint3(axis_unit(pressure_axis)) + (first + lane) * uint3(axis_unit(across)) + row * uint3(axis_unit(down)); };
    const auto sampled = [&](const uint at) {
        const auto held = [&](const uint lane) { return lane < rows.count ? input.read(place(at, lane)).r : 0.0F; };
        return float4(held(0U), held(1U), held(2U), held(3U));
    };
    const auto rate = [&](const uint dim, const auto order) {
        const float shift = 0.5F * (float(grid.open_below[dim]) + float(grid.open_above[dim]));
        const auto mode = order * (1.0F + float(grid.joined[dim])) + shift;
        const auto swing = 2.0F * metal::sinpi(0.5F * mode / float(grid.cells[dim])) / grid.spacing[dim];
        return swing * swing;
    };
    const uint4 offsets(0U, 1U, 2U, 3U);
    const float4 transverse = pressure_forward != 0U && pressure_inverse != 0U ? rate(across, float4(first + offsets)) + rate(down, float(row)) : float4(0.0F);
    const Fourier_waves waves = fold(Steps<2U>(pressure_forward + pressure_inverse), Fourier_line::storage(scratch, line.size, local.y), [&](const uint leg, const Fourier_waves held) {
        const bool onward = pressure_forward != 0U && leg == 0U;
        const auto coefficient = [&](const uint order) {
            return pressure_forward != 0U ? axis.coefficient(order, held) * safe_div(-float4(offsets < rows.count), transverse + rate(pressure_axis, float(order))) : sampled(order);
        };
        return line(held, onward ? 1.0F : -1.0F, [&](const uint at) { return onward ? axis.extended(axis.shuffled(at), sampled) : axis.wave(at, coefficient); });
    });
    each_share<shading_fourier_longest>(line.size, line.worker, [&](const uint at) {
        const uint cell = pressure_inverse != 0U ? axis.landed(at) : at;
        const auto write = [&] {
            const float4 value = pressure_inverse != 0U ? axis.alternated(cell) / float(line.size) * waves(at) : axis.coefficient(cell, waves);
            each(rows, [&](const uint lane) { output.write(float4(value[lane]), place(cell, lane)); });
        };
        cell < axis.cells ? write() : void();
    });
}
