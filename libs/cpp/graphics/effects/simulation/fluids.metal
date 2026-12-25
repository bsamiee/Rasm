#include "graphics/shading/gradient_noise.h"

#include "graphics/effects/simulation/fluids.h"

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Step {
    fluid_step record;
    Flow flow;

    template <typename Texture>
    static auto of(constant fluid_step& step, const Texture cells, const Grid_field velocity, const Grid_field faces) -> Step {
        return {step, {Grid::of(step.domain, cells), velocity, faces, float3(step.fluid.wind)}};
    }

    auto stirring(const float3 point) const -> float3 {
        const fluid_parameters fluid = record.fluid;
        const auto slope = [&](const uint axis) { return gradient_differential(Noise_point(float4(point / fluid.eddy, record.time / fluid.eddy_life)), branch(fluid.seed, axis)).derivative.xyz; };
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
        const auto strength = [&](const float3 at) { return vorticity.sample(grid_linear, flow.grid.coordinate(at)).w; };
        const auto rise = [&](const uint axis) {
            const float3 step = float3(axis_unit(axis));
            return (strength(place + step) - strength(place - step)) / flow.grid.spacing[axis];
        };
        return record.fluid.confinement * flow.grid.narrowest() * metal::cross(safe_normalize(along_axes(rise)), spin.xyz);
    }

    auto smoothed(const float3 place, const float3 center) const -> float3 {
        const Grid grid = flow.grid;
        const float fastest = 0.5F / (record.interval * metal::dot(metal::select(float3(0.0F), 1.0F / (grid.spacing * grid.spacing), grid.cells > 1), 1.0F));
        return metal::min(record.fluid.viscosity, fastest) * fold(0U, 3U, 1U, float3(0.0F), [&](const uint axis, const float3 held) {
            const float3 step = float3(axis_unit(axis));
            return held + (flow(place + step) + flow(place - step) - 2.0F * center) / (grid.spacing[axis] * grid.spacing[axis]);
        });
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [BOUNDARIES]

[[kernel]] void fluid_boundaries(Grid_output faces [[texture(0)]],
    Grid_output walls [[texture(1)]],
    constant fluid_step& step [[buffer(0)]],
    const device fluid_obstacle* obstacles [[buffer(1)]]) {
    const uint3 index = grid_index();
    struct Wall {
        float share;
        float3 velocity;
    };

    const Grid grid = Grid::of(step.domain, faces);
    const float width = grid.narrowest();
    const auto met = [&](const float3 point) {
        return fold(0U, step.obstacles, 1U, Wall{0.0F, float3(0.0F)}, [&](const uint at, const Wall held) {
            const fluid_obstacle obstacle = obstacles[at];
            const float share = occupied(obstacle.shape, point, width);
            return share > held.share ? Wall{share, float3(obstacle.velocity) + metal::cross(float3(obstacle.spin), point - float3(obstacle.shape.center))} : held;
        });
    };
    const float3 middle = grid.center(int3(index));
    const auto below = [&](const uint axis) { return met(middle - 0.5F * float3(axis_unit(axis)) * grid.spacing); };
    const Wall x = below(0U);
    const Wall y = below(1U);
    const Wall z = below(2U);
    faces.write(1.0F - float4(x.share, y.share, z.share, met(middle).share), index);
    walls.write(float4(x.velocity.x, y.velocity.y, z.velocity.z, 0.0F), index);
}

// --- [VELOCITY]

[[kernel]] void fluid_vorticity(Grid_output vorticity [[texture(0)]],
    const Grid_field velocity [[texture(1)]],
    constant fluid_step& step [[buffer(0)]]) {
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
    const float lift = metal::dot(quantity.sample(grid_linear, across), float4(fluid.lift));
    const float3 pushed = metal::is_null_texture(force) ? float3(0.0F) : force.sample(grid_linear, across).xyz / fluid.density;
    const float3 confined = fluid.confinement > 0.0F ? held.confined(vorticity, place, vorticity.sample(grid_linear, across)) : float3(0.0F);
    const float3 smoothed = fluid.viscosity > 0.0F ? held.smoothed(place, current) : float3(0.0F);
    const float3 slowed = approached(fluid.drag, step.interval) / step.interval * (float3(fluid.wind) - current);
    const float dilation = metal::is_null_texture(reaction) ? 0.0F : reaction.sample(grid_linear, across).r;
    const float4 own(lift * float3(fluid.up) + pushed + confined + smoothed + slowed + held.stirring(point), dilation);
    acceleration.write(fold(0U, step.sources, 1U, own, [&](const uint at, const float4 summed) {
        const fluid_source source = sources[at];
        const float share = supplied(source, point, grid.narrowest(), step.time, step.interval);
        return summed + share * float4(approached(source.push, step.interval) / step.interval * (float3(source.velocity) - current), source.expansion);
    }), index);
}

[[kernel]] void fluid_velocity_predict(Grid_output predicted [[texture(0)]],
    const Grid_field velocity [[texture(1)]],
    const Grid_field faces [[texture(2)]],
    constant fluid_step& step [[buffer(0)]]) {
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
        const float returned = carried.component(flow.departed(place, -step.interval), axis);
        const float3 origin = flow.departed(place, step.interval);
        const auto range = limited(flow.grid, origin + half_step, [&](const int3 at) { return velocity.read(uint3(at))[axis]; });
        const float corrected = range.clamped(metal::fma(0.5F * step.fluid.sharpness, velocity.read(index)[axis] - returned, forward));
        const float settled = flow.grid.enclosed(origin) < 1.0F ? forward : corrected;
        return metal::fma(step.interval, acceleration.sample(grid_linear, flow.grid.coordinate(place))[axis], settled);
    };
    output.write(float4(along_axes(advanced), 0.0F), index);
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
        const int3 next = grid.wrapped(cell + axis_unit(axis));
        const float below = cell[axis] > 0 || grid.joined[axis] || grid.open_below[axis] ? passing(index, axis) : 0.0F;
        const float above = grid.holds(next) ? passing(uint3(next), axis) : grid.open_above[axis] ? passing(index, axis) : 0.0F;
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
        const int3 before = grid.wrapped(cell - axis_unit(axis));
        const bool inside = grid.holds(before);
        const float slope = (inside ? held - pressure.read(uint3(before)).r : 2.0F * held) / grid.spacing[axis];
        const bool open = (inside || grid.open_below[axis]) && (free || faces.read(index)[axis] > 0.0F);
        return open ? velocity.read(index)[axis] - slope : inside && !free ? walls.read(index)[axis] : 0.0F;
    };
    output.write(float4(along_axes(released), 0.0F), index);
}

// --- [QUANTITIES]

[[kernel]] void fluid_quantity_predict(Grid_output predicted [[texture(0)]],
    const Grid_field quantity [[texture(1)]],
    const Grid_field velocity [[texture(2)]],
    const Grid_field faces [[texture(3)]],
    constant fluid_step& step [[buffer(0)]]) {
    const uint3 index = grid_index();
    const Flow flow = Step::of(step, velocity, velocity, faces).flow;
    const Grid fine = Grid::of(step.domain, quantity);
    const float3 ratio = float3(flow.grid.cells) / float3(fine.cells);
    const float3 origin = flow.departed((float3(index) + 0.5F) * ratio, step.interval) / ratio;
    predicted.write(quantity.sample(grid_linear, fine.coordinate(origin)) * fine.enclosed(origin), index);
}

[[kernel]] void fluid_quantity(Grid_output output [[texture(0)]],
    const Grid_field quantity [[texture(1)]],
    const Grid_field velocity [[texture(2)]],
    const Grid_field faces [[texture(3)]],
    const Grid_field predicted [[texture(4)]],
    constant fluid_step& step [[buffer(0)]],
    const device fluid_source* sources [[buffer(1)]]) {
    const uint3 index = grid_index();
    const Flow flow = Step::of(step, velocity, velocity, faces).flow;
    const fluid_parameters fluid = step.fluid;
    const Grid fine = Grid::of(step.domain, quantity);
    const float3 ratio = float3(flow.grid.cells) / float3(fine.cells);
    const float3 place = (float3(index) + 0.5F) * ratio;
    const float3 point = fine.center(int3(index));
    const float3 origin = flow.departed(place, step.interval) / ratio;
    const float3 reached = flow.departed(place, -step.interval) / ratio;
    const float4 current = quantity.read(index);
    const float4 forward = predicted.read(index);
    const float4 returned = predicted.sample(grid_linear, fine.coordinate(reached));
    const auto range = limited(fine, origin, [&](const int3 at) { return quantity.read(uint3(at)); });
    const float4 corrected = range.clamped(metal::fma(float4(0.5F * fluid.sharpness), current - returned, forward));
    const float4 carried = fine.enclosed(origin) < 1.0F ? forward : corrected;
    const auto spread = [&] {
        const float3 steepness = metal::select(float3(0.0F), 1.0F / (fine.spacing * fine.spacing), fine.cells > 1);
        const float fastest = 0.5F / (step.interval * metal::dot(steepness, 1.0F));
        return step.interval * metal::min(fluid.diffusivity, fastest) * fold(0U, 3U, 1U, float4(0.0F), [&](const uint axis, const float4 held) {
            const float3 along = float3(axis_unit(axis));
            const auto beside = [&](const float side) { return quantity.sample(grid_linear, fine.coordinate(float3(index) + 0.5F + side * along)); };
            return held + steepness[axis] * (beside(1.0F) + beside(-1.0F) - 2.0F * current);
        });
    };
    const float4 faded = (carried + (fluid.diffusivity > 0.0F ? spread() : float4(0.0F))) * metal::exp(-step.interval * float4(fluid.decay));
    const float4 filled = fold(0U, step.sources, 1U, faded, [&](const uint at, const float4 held) {
        const fluid_source source = sources[at];
        return metal::mix(held, float4(source.quantity), supplied(source, point, fine.narrowest(), step.time, step.interval) * approached(source.rate, step.interval));
    });
    output.write(filled * metal::saturate(flow.open(place)), index);
}

// --- [MEASURES]

[[kernel]] void fluid_speed(const Grid_cells velocity [[texture(0)]], constant simulation_domain& domain [[buffer(0)]], device metal::atomic_uint& fastest [[buffer(1)]]) {
    const Grid grid = Grid::of(domain, velocity);
    const float3 crossed = metal::abs(velocity.read(grid_index()).xyz) / grid.spacing;
    const uint most = metal::simd_max(as_type<uint>(metal::max3(crossed.x, crossed.y, crossed.z)));
    metal::simd_is_first() ? void(metal::atomic_fetch_max_explicit(&fastest, most, metal::memory_order_relaxed)) : void();
}

[[kernel]] void simulation_clear(Grid_output output [[texture(0)]]) { output.write(float4(0.0F), grid_index()); }
