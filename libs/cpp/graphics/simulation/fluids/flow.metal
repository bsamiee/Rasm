#include "flow.h"
#include "graphics/shading/fields/gradient_noise.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/simulation/domain.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Step {
    fluid_step record;
    Flow flow;

    template <typename Texture>
    [[gnu::always_inline]] static auto of(constant fluid_step& step, const Texture cells, const Grid_field velocity, const Grid_field faces) -> Step {
        return {step, {Grid::of(step.domain, cells), velocity, faces, float3(step.fluid.wind)}};
    }

    auto stirring(const float3 point) const -> float3 {
        const fluid_parameters fluid = record.fluid;
        const auto slope = [&](const uint axis) { return gradient_noise_slope(float4(point / fluid.eddy, record.time / fluid.eddy_life), branch(fluid.seed, axis)).xyz; };
        const auto curl = [&] {
            const float3 x = slope(0U);
            const float3 y = slope(1U);
            const float3 z = slope(2U);
            return float3(z.y - y.z, x.z - z.x, y.x - x.y);
        };
        const float3 flat = metal::select(float3(0.0F), float3(1.0F), flow.grid.cells > 1);
        return fluid.turbulence > 0.0F ? fluid.turbulence * flat * curl() : float3(0.0F);
    }

    auto confined(const Grid_field vorticity, const float3 place, const float4 spin) const -> float3 {
        const Grid grid = flow.grid;
        const float3 rise = volume_slope(grid.spacing, [&](const int3 step) { return vorticity.sample(grid_linear, grid.coordinate(place + float3(step))).w; });
        return record.fluid.confinement * grid.narrowest() * metal::cross(safe_normalize(rise), spin.xyz);
    }
};

struct Quantity_face {
    int3 lower;
    int3 upper;
    float carried;
    float spread;
};

struct Transport {
    Grid fine;
    Flow flow;
    Grid_cells provisional;
    Grid_cells pressure;
    float interval;
    float diffusion;

    auto position(const float3 place) const -> float3 { return place * float3(flow.grid.cells) / float3(fine.cells); }

    auto opened(const int3 cell) const -> bool { return flow.open(position(float3(cell) + 0.5F)) > 0.0F; }

    auto face(const int3 boundary, const uint axis) const -> Quantity_face {
        const int3 upper = fine.around(boundary);
        const int3 lower = fine.around(boundary - axis_unit(axis));
        const bool below = fine.holds(lower);
        const bool above = fine.holds(upper);
        const bool joined = fine.cells[axis] > 1 && (below ? opened(lower) : fine.open_below[axis]) && (above ? opened(upper) : fine.open_above[axis]);
        const auto exchange = [&] {
            const float3 shift = 0.5F * float3(axis_unit(axis));
            const float3 place = position(float3(upper) + 0.5F - shift);
            const float share = !above || metal::is_null_texture(flow.faces) ? 1.0F : metal::saturate(flow.faces.sample(grid_linear, flow.grid.coordinate(place + shift))[axis]);
            const auto outlet = [&] {
                const uint3 at = uint3(metal::min(metal::max(int3(metal::floor(place - shift)), int3(0)), flow.grid.cells - 1));
                return provisional.read(at)[axis] + 2.0F * pressure.read(at).r / flow.grid.spacing[axis];
            };
            const float carried = share * interval * (above ? flow.component(place, axis) : outlet()) / fine.spacing[axis];
            return Quantity_face{lower, upper, carried, share * diffusion / (fine.spacing[axis] * fine.spacing[axis])};
        };
        return joined ? exchange() : Quantity_face{lower, upper, 0.0F, 0.0F};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto outflow(const Quantity_face face, const float direction) -> float { return metal::max(direction * face.carried, 0.0F) + face.spread; }

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [BOUNDARIES]

[[kernel]] void fluid_boundaries(Grid_output faces [[texture(0)]], Grid_output walls [[texture(1)]], constant fluid_step& step [[buffer(0)]], const device fluid_obstacle* obstacles [[buffer(1)]]) {
    struct Walls {
        float4 share;
        float3 velocity;
    };

    const uint3 index = grid_index();
    const Grid grid = Grid::of(step.domain, faces);
    const float width = grid.narrowest();
    const float3 middle = grid.center(int3(index));
    const auto below = [&](const uint axis) { return middle - 0.5F * float3(axis_unit(axis)) * grid.spacing; };
    const Walls met = fold(Steps<fluid_most_obstacles>(step.obstacles), Walls{float4(0.0F), float3(0.0F)}, [&](const uint at, const Walls held) {
        const fluid_obstacle obstacle = obstacles[at];
        const float4 share(along_axes([&](const uint axis) { return occupied(obstacle.shape, below(axis), width); }), occupied(obstacle.shape, middle, width));
        const auto passing = [&](const uint axis) { return (float3(obstacle.velocity) + metal::cross(float3(obstacle.spin), below(axis) - float3(obstacle.shape.center)))[axis]; };
        return Walls{metal::max(held.share, share), metal::select(held.velocity, along_axes(passing), share.xyz > held.share.xyz)};
    });
    faces.write(1.0F - met.share, index);
    metal::is_null_texture(walls) ? void() : walls.write(float4(met.velocity, 0.0F), index);
}

// --- [VELOCITY]

[[kernel]] void fluid_vorticity(Grid_output vorticity [[texture(0)]], const Grid_field velocity [[texture(1)]], constant fluid_step& step [[buffer(0)]]) {
    const uint3 index = grid_index();
    const Flow flow = Step::of(step, velocity, velocity, Grid_field()).flow;
    const float3 place = float3(index) + 0.5F;
    const auto change = [&](const uint axis) {
        const float3 along = float3(axis_unit(axis));
        return (flow(place + along) - flow(place - along)) / (2.0F * flow.grid.spacing[axis]);
    };
    const float3 x = change(0U);
    const float3 y = change(1U);
    const float3 z = change(2U);
    const float3 spin(y.z - z.y, z.x - x.z, x.y - y.x);
    vorticity.write(float4(spin, metal::length(spin)), index);
}

[[kernel]] void fluid_forces(Grid_output acceleration [[texture(0)]],
    const Grid_field velocity [[texture(1)]],
    const Grid_field vorticity [[texture(2)]],
    const Grid_field quantity [[texture(3)]],
    const Grid_field reaction [[texture(4)]],
    const Grid_field force [[texture(5)]],
    constant fluid_step& step [[buffer(0)]],
    const device fluid_source* sources [[buffer(1)]]) {
    const uint3 index = grid_index();
    const Step held = Step::of(step, velocity, velocity, Grid_field());
    const Grid grid = held.flow.grid;
    const fluid_parameters fluid = step.fluid;
    const float3 place = float3(index) + 0.5F;
    const float3 point = grid.center(int3(index));
    const float3 across = grid.coordinate(place);
    const float3 current = held.flow(place);
    const auto averaged = [&](const Grid_field field) { return block_mean<fluid_most_refinement>(Blocks::between(field, velocity), index, [&](const uint3 cell) { return field.read(cell); }); };
    const auto toward = [&](const float rate, const float3 wanted) { return shading::removed_share(rate * step.interval) / step.interval * (wanted - current); };
    const float3 lifted = metal::dot(averaged(quantity), float4(fluid.lift)) * float3(fluid.up);
    const float3 pushed = metal::is_null_texture(force) ? float3(0.0F) : force.sample(grid_linear, across).xyz / fluid.density;
    const float3 confined = fluid.confinement > 0.0F ? held.confined(vorticity, place, vorticity.sample(grid_linear, across)) : float3(0.0F);
    const auto smoothed = [&] { return grid.diffusing(fluid.viscosity, step.interval) * laplacian(grid, [&](const int3 beside) { return held.flow(place + float3(beside)); }); };
    const float3 slowed = fluid.viscosity > 0.0F ? smoothed() : float3(0.0F);
    const float dilation = metal::is_null_texture(reaction) ? 0.0F : averaged(reaction).r;
    const float4 own(lifted + pushed + confined + slowed + toward(fluid.drag, float3(fluid.wind)) + held.stirring(point), dilation);
    acceleration.write(fold(Steps<fluid_most_sources>(step.sources),
                           own,
                           [&](const uint at, const float4 summed) {
                               const fluid_source source = sources[at];
                               const float active = active_time(source, step.time, step.interval);
                               const float share = supplied(source, point, grid.narrowest(), step.time, active) / step.interval;
                               return summed + share * float4(shading::removed_share(source.push * active) * (float3(source.velocity) - current), active * source.expansion);
                           }),
        index);
}

[[kernel]] void fluid_velocity_predict(Grid_output predicted [[texture(0)]], const Grid_field velocity [[texture(1)]], const Grid_field faces [[texture(2)]], constant fluid_step& step [[buffer(0)]]) {
    const uint3 index = grid_index();
    const Flow flow = Step::of(step, velocity, velocity, faces).flow;
    const auto carried = [&](const uint axis) { return flow.component(flow.departed(float3(index) + 0.5F - 0.5F * float3(axis_unit(axis)), step.interval), axis); };
    predicted.write(float4(along_axes(carried), 0.0F), index);
}

[[kernel]] void fluid_velocity(Grid_output output [[texture(0)]],
    const Grid_field velocity [[texture(1)]],
    const Grid_field faces [[texture(2)]],
    const Grid_field predicted [[texture(3)]],
    const Grid_field acceleration [[texture(4)]],
    constant fluid_step& step [[buffer(0)]]) {
    const uint3 index = grid_index();
    const Flow flow = Step::of(step, velocity, velocity, faces).flow;
    const Flow carried{flow.grid, predicted, faces, flow.wind};
    const auto advanced = [&](const uint axis) {
        const float3 half_step = 0.5F * float3(axis_unit(axis));
        const float3 place = float3(index) + 0.5F - half_step;
        const float forward = predicted.read(index)[axis];
        const auto corrected = [&] {
            const float returned = carried.component(flow.departed(place, -step.interval), axis);
            const float3 origin = flow.departed(place, step.interval);
            const auto range = limited(flow.grid, origin + half_step, [&](const int3 at) { return velocity.read(uint3(at))[axis]; });
            const float sharpened = range.clamped(metal::fma(0.5F * step.fluid.sharpness, velocity.read(index)[axis] - returned, forward));
            return flow.grid.enclosed(origin) < 1.0F ? forward : sharpened;
        };
        const float settled = step.fluid.sharpness > 0.0F ? corrected() : forward;
        return metal::fma(step.interval, acceleration.sample(grid_linear, flow.grid.coordinate(place))[axis], settled);
    };
    output.write(dithered(float4(along_axes(advanced), 0.0F), uint4(index, as_type<uint>(step.time))), index);
}

[[kernel]] void fluid_divergence(Grid_output source [[texture(0)]],
    const Grid_cells velocity [[texture(1)]],
    const Grid_cells faces [[texture(2)]],
    const Grid_cells walls [[texture(3)]],
    const Grid_cells acceleration [[texture(4)]],
    constant fluid_step& step [[buffer(0)]]) {
    const uint3 index = grid_index();
    const Grid grid = Grid::of(step.domain, velocity);
    const int3 cell = int3(index);
    const bool free = metal::is_null_texture(faces);
    const auto passing = [&](const uint3 at, const uint axis) {
        const float flow = velocity.read(at)[axis];
        return free ? flow : metal::mix(walls.read(at)[axis], flow, faces.read(at)[axis]);
    };
    const auto balance = [&](const uint axis) {
        const int3 next = grid.around(cell + axis_unit(axis));
        const float below = cell[axis] > 0 || grid.joined[axis] || grid.open_below[axis] ? passing(index, axis) : 0.0F;
        const float above = grid.holds(next) ? passing(uint3(next), axis) : grid.open_above[axis] ? velocity.read(index)[axis] : 0.0F;
        return (above - below) / grid.spacing[axis];
    };
    source.write(float4(metal::dot(along_axes(balance), 1.0F) - acceleration.read(index).w), index);
}

[[kernel]] void fluid_project(Grid_output output [[texture(0)]],
    const Grid_cells velocity [[texture(1)]],
    const Grid_cells pressure [[texture(2)]],
    const Grid_cells faces [[texture(3)]],
    const Grid_cells walls [[texture(4)]],
    constant fluid_step& step [[buffer(0)]]) {
    const uint3 index = grid_index();
    const Grid grid = Grid::of(step.domain, velocity);
    const int3 cell = int3(index);
    const float held = pressure.read(index).r;
    const bool free = metal::is_null_texture(faces);
    const auto released = [&](const uint axis) {
        const int3 before = grid.around(cell - axis_unit(axis));
        const bool inside = grid.holds(before);
        const float slope = (inside ? held - pressure.read(uint3(before)).r : 2.0F * held) / grid.spacing[axis];
        const bool open = (inside || grid.open_below[axis]) && (free || faces.read(index)[axis] > 0.0F);
        return open ? velocity.read(index)[axis] - slope : inside ? walls.read(index)[axis] : 0.0F;
    };
    output.write(dithered(float4(along_axes(released), 0.0F), uint4(index, ~as_type<uint>(step.time))), index);
}

// --- [SCALAR_TRANSPORT]

[[kernel]] void fluid_quantity_rates(Grid_output rates [[texture(0)]],
    const Grid_field velocity [[texture(1)]],
    const Grid_field faces [[texture(2)]],
    const Grid_cells provisional [[texture(3)]],
    const Grid_cells pressure [[texture(4)]],
    constant fluid_step& step [[buffer(0)]]) {
    const int3 cell = int3(grid_index());
    const Flow flow = Step::of(step, velocity, velocity, faces).flow;
    const Grid fine = Grid::of(step.domain, rates);
    const Transport transport{fine, flow, provisional, pressure, step.interval, step.interval * fine.diffusing(step.fluid.diffusivity, step.interval)};
    const auto lost = [&](const uint axis) { return outflow(transport.face(cell, axis), -1.0F) + outflow(transport.face(cell + axis_unit(axis), axis), 1.0F); };
    rates.write(float4(metal::dot(along_axes(lost), 1.0F)), uint3(cell));
}

[[kernel]] void fluid_quantity(Grid_output output [[texture(0)]],
    const Grid_field quantity [[texture(1)]],
    const Grid_field velocity [[texture(2)]],
    const Grid_field faces [[texture(3)]],
    const Grid_cells rates [[texture(4)]],
    const Grid_cells provisional [[texture(5)]],
    const Grid_cells pressure [[texture(6)]],
    constant fluid_step& step [[buffer(0)]],
    const device fluid_source* sources [[buffer(1)]]) {
    const uint3 index = grid_index();
    const Flow flow = Step::of(step, velocity, velocity, faces).flow;
    const fluid_parameters fluid = step.fluid;
    const Grid fine = Grid::of(step.domain, quantity);
    const Transport transport{fine, flow, provisional, pressure, step.interval, step.interval * fine.diffusing(fluid.diffusivity, step.interval)};
    const int3 cell = int3(index);
    const float3 point = fine.center(cell);
    const auto sent = [&](const int3 donor, const uint axis, const float advection, const float spread, const float direction) -> float4 {
        const auto outgoing = [&] {
            const float4 held = quantity.read(uint3(donor));
            const float rate = rates.read(uint3(donor)).r;
            const auto sharpened = [&] {
                const auto read = [&](const int3 offset) {
                    const int3 near = fine.around(donor + offset);
                    return fine.holds(near) && transport.opened(near) ? quantity.read(uint3(near)) : held;
                };
                const float4 below = held - read(-axis_unit(axis));
                const float4 above = read(axis_unit(axis)) - held;
                const float4 slope = metal::select(float4(0.0F), metal::copysign(metal::min(metal::abs(below), metal::abs(above)), below), below * above > 0.0F);
                return advection * direction * 0.5F * fluid.sharpness * metal::saturate(1.0F - rate) * slope;
            };
            return ((advection + spread) * held + (advection > 0.0F && fluid.sharpness > 0.0F ? sharpened() : float4(0.0F))) / metal::max(1.0F, rate);
        };
        return advection + spread > 0.0F && fine.holds(donor) ? outgoing() : float4(0.0F);
    };
    const auto flux = [&](const int3 boundary, const uint axis) {
        const Quantity_face face = transport.face(boundary, axis);
        return sent(face.lower, axis, metal::max(face.carried, 0.0F), face.spread, 1.0F) - sent(face.upper, axis, metal::max(-face.carried, 0.0F), face.spread, -1.0F);
    };
    const float4 carried = fold(Steps<3U>(), quantity.read(index), [&](const uint axis, const float4 held) { return held + flux(cell, axis) - flux(cell + axis_unit(axis), axis); });
    const float4 faded = carried * metal::exp(-step.interval * float4(fluid.decay));
    const float4 filled = fold(Steps<fluid_most_sources>(step.sources), faded, [&](const uint at, const float4 held) {
        const fluid_source source = sources[at];
        const float active = active_time(source, step.time, step.interval);
        return metal::mix(held, float4(source.quantity) * tinted(source.shape, point), supplied(source, point, fine.narrowest(), step.time, active) * shading::removed_share(source.rate * active));
    });
    output.write(transport.opened(cell) ? dithered(filled, uint4(index, as_type<uint>(step.time))) : float4(0.0F), index);
}

// --- [DIAGNOSTICS]

[[kernel]] void fluid_speed(const Grid_cells velocity [[texture(0)]],
    const Grid_cells acceleration [[texture(1)]],
    const Grid_cells quantity [[texture(2)]],
    const Grid_cells reaction [[texture(3)]],
    const Grid_cells pressure [[texture(4)]],
    constant fluid_step& step [[buffer(0)]],
    device metal::atomic_uint& fastest [[buffer(1)]]) {
    const uint3 index = grid_index();
    const Grid grid = Grid::of(step.domain, velocity);
    const float3 crossed = metal::select(float3(0.0F), (metal::abs(velocity.read(index).xyz) + step.interval * metal::abs(acceleration.read(index).xyz)) / grid.spacing, grid.cells > 1);
    const float broken = block_mean<fluid_most_refinement>(
        Blocks::between(quantity, velocity), index, [&](const uint3 at) { return float(!present(quantity.read(at)) || (!metal::is_null_texture(reaction) && !present(reaction.read(at).xy))); });
    const bool bounded = present(crossed) && present(pressure.read(index).r) && broken == 0.0F;
    const uint most = metal::simd_max(as_type<uint>(bounded ? metal::dot(crossed, 1.0F) : INFINITY));
    metal::simd_is_first() ? void(metal::atomic_fetch_max_explicit(&fastest, most, metal::memory_order_relaxed)) : void();
}

[[kernel]] void simulation_clear(Grid_output output [[texture(0)]]) { output.write(float4(0.0F), grid_index()); }
