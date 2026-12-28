#include "flow.hxx"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/simulation/domain.h"
#include "matter.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float balance_steps = 0x1p20F;

constant uint flow_followed [[function_constant(simulation_constant_followed)]];

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Read>
[[gnu::always_inline]] inline auto limited(const Grid grid, const float3 place, const Read read) {

    struct Range {
        decltype(read(int3(0))) low;
        decltype(read(int3(0))) high;

        auto clamped(const decltype(read(int3(0))) value) const -> decltype(read(int3(0))) { return metal::clamp(value, low, high); }
    };

    const int3 first = int3(metal::floor(place - 0.5F));
    return fold(Steps<8U>(grid.cells.z > 1 ? 8U : 4U), Range{decltype(read(int3(0)))(INFINITY), decltype(read(int3(0)))(-INFINITY)}, [&](const uint corner, const Range held) {
        const decltype(read(int3(0))) value = read(metal::clamp(grid.wrapped(first + int3(cell_of(corner, uint3(2U)))), 0, grid.cells - 1));
        return Range{metal::min(held.low, value), metal::max(held.high, value)};
    });
}

inline auto confined(const Moment& moment, const float strength, const metal::texture3d<float> vorticity, const float3 place) -> float3 {
    const Grid grid = moment.flow.grid;
    const auto spun = [&](const float3 at) { return vorticity.sample(grid_linear, grid.coordinate(at)); };
    const auto gathered = [&] {
        const float3 rise = volume_slope(grid.spacing, [&](const int3 step) { return spun(place + float3(step)).w; });
        return strength * grid.narrowest() * metal::cross(safe_normalize(rise), spun(place).xyz);
    };
    return strength > 0.0F ? gathered() : float3(0.0F);
}

MEANING("Velocity a source gives at a point: held back along its rim, and carrying its eddies out as it goes") [[gnu::always_inline]] inline auto streaming(
    const simulation_fluid_source source, const Grid grid, const float3 point, const float time) -> float3 {
    const simulation_mouth mouth = source.mouth;
    const simulation_shape shape = resolved_shape(source.shape, grid);
    const float3 velocity(source.velocity);
    const float speed = metal::length(velocity);
    const float3 way = metal::abs(graphics::shading::inverse_rotated(float4(shape.turn), velocity));
    const bool3 open = axis_unit(way.x >= metal::max(way.y, way.z) ? 0U : way.y >= way.z ? 1U : 2U) > 0 || grid.cells <= 1;
    const float3 extent(shape.extent);
    const auto risen = [&] {
        const simulation_shape across = with<&simulation_shape::extent>(shape, packed_float3(metal::select(extent, float3(FLT_MAX), open)));
        const float left = 1.0F - metal::saturate(-box_distance(across, point) / mouth.rim);
        return 1.0F - left * left;
    };
    const auto unsettled = [&] {
        const float3 beside = metal::select(extent, float3(0.0F), open);
        const float width = mouth.eddy > 0.0F ? mouth.eddy : 2.0F * metal::max3(beside.x, beside.y, beside.z);
        const float3 place = (point - time * velocity) / metal::max(width, 2.0F * grid.narrowest());
        return speed * mouth.unsteadiness * float3(grid.cells > 1) * along_axes([&](const uint axis) { return gradient_noise<float>(place, branch(mouth.seed, axis)); });
    };
    const float3 swung = mouth.unsteadiness > 0.0F ? velocity + unsettled() : velocity;
    return speed > 0.0F && mouth.rim > 0.0F ? risen() * swung : swung;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void simulation_fill(metal::texture3d<float, metal::access::write> output [[texture(0)]], constant packed_float4& value [[buffer(0)]]) { output.write(float4(value), grid_index()); }

[[kernel]] void simulation_matter_rest(metal::texture3d<float, metal::access::write> output [[texture(0)]], constant simulation_fluid_frame& step [[buffer(0)]]) {
    const uint3 index = grid_index();
    output.write(resting(step, grid_over(step.domain, output).center(int3(index))).lanes(), index);
}

// --- [PLAYBACK]

constexpr constant simulation_air_column still_air{};

[[kernel]] void simulation_fluid_between(metal::texture3d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> picture [[texture(1)]],
    const metal::texture3d<float> before [[texture(2)]],
    const metal::texture3d<float> after [[texture(3)]],
    const metal::texture3d<float> forward [[texture(4)]],
    const metal::texture3d<float> backward [[texture(5)]],
    const metal::texture3d<float> earlier_faces [[texture(6)]],
    const metal::texture3d<float> later_faces [[texture(7)]],
    constant simulation_fluid_blend& blend [[buffer(0)]]) {
    const uint3 index = grid_index();
    const Grid coarse = grid_over(blend.domain, forward);
    const Grid fine = grid_over(blend.domain, output);
    const float3 center = float3(index) + 0.5F;
    const bool staggered = blend.role == simulation_fluid_role_velocity;
    const auto carried = [&](const metal::texture3d<float> state, const metal::texture3d<float> velocity, const metal::texture3d<float> faces, const float interval) {
        const Flow flow{coarse, velocity, faces, &still_air};
        const auto sampled = [&](const float3 shift) {
            const float3 ratio = float3(coarse.cells) / float3(fine.cells);
            const float3 place = flow.departed((center - shift) * ratio, interval) / ratio + shift;
            return state.sample(grid_linear, fine.coordinate(place)) * fine.fallen(place);
            return metal::powr(1.0F + relative * relative, -0.5F * power);
        const auto face = [&](const uint axis) { return sampled(0.5F * float3(axis_unit(axis)))[axis]; };
        return staggered ? float4(along_axes(face), 0.0F) : sampled(float3(0.0F));
    };
    const float4 first = carried(before, forward, earlier_faces, blend.share * blend.interval);
    const float4 last = carried(after, backward, later_faces, (blend.share - 1.0F) * blend.interval);
    const float offset = blend.role == simulation_fluid_role_matter ? blend.rebased : 0.0F;
    const float gain = blend.role == simulation_fluid_role_pressure ? blend.pressure : 1.0F;
    const float4 shifted = gain * first + float4(offset, 0.0F, 0.0F, 0.0F);
    const float4 mixed = metal::mix(shifted, last, blend.share);
    const float4 moved = staggered || blend.role == simulation_fluid_role_motion ? mixed * blend.rate
                         : blend.role == simulation_fluid_role_vorticity         ? float4(mixed.xyz * blend.rate, metal::length(mixed.xyz) * metal::abs(blend.rate))
                                                                                 : mixed;
    output.write(moved, index);
    metal::is_null_texture(picture) ? void() : picture.write(moved, uint2(index.x, uint(fine.cells.y) - 1U - index.y));
}

// --- [FORCES]

[[kernel]] void simulation_motion(metal::texture3d<float, metal::access::write> motion [[texture(0)]],
    metal::texture2d<float, metal::access::write> picture [[texture(1)]],
    metal::texture3d<float, metal::access::write> vorticity [[texture(2)]],
    const metal::texture3d<float> velocity [[texture(3)]],
    const metal::texture3d<float> faces [[texture(4)]],
    constant simulation_fluid_frame& step [[buffer(0)]]) {
    const uint3 index = grid_index();
    const Flow flow = Moment::of(step, velocity, velocity, faces).flow;
    const float3 place = float3(index) + 0.5F;
    const auto move = [&] {
        const float3 moved = flow(place);
        const auto leaving = [&](const uint axis) {
            const float3 beside = 0.5F * float3(axis_unit(axis));
            return (flow.component(place + beside, axis) - flow.component(place - beside, axis)) / flow.grid.spacing[axis];
        };
        motion.write(float4(moved, metal::dot(along_axes(leaving), float3(flow.grid.cells > 1))), index);
        metal::is_null_texture(picture) ? void() : picture.write(float4(moved.xy, 0.0F, 0.0F), uint2(index.x, uint(flow.grid.cells.y) - 1U - index.y));
    };
    const auto turn = [&] {
        const float3 spin = flow.spin(place);
        vorticity.write(float4(spin, metal::length(spin)), index);
    };
    metal::is_null_texture(motion) ? void() : move();
    metal::is_null_texture(vorticity) ? void() : turn();
}

[[kernel]] void simulation_forces(metal::texture3d<float, metal::access::write> acceleration [[texture(0)]],
    const metal::texture3d<float> velocity [[texture(1)]],
    const metal::texture3d<float> vorticity [[texture(2)]],
    const metal::texture3d<float, metal::access::read> loads [[texture(3)]],
    const metal::texture3d<float, metal::access::read> faces [[texture(4)]],
    device simulation_balance& balance [[buffer(0)]],
    constant simulation_fluid_frame& step [[buffer(1)]],
    const device uchar* const rows [[buffer(2)]]) {
    const uint3 index = grid_index();
    const Moment moment = Moment::of(step, velocity, velocity, metal::texture3d<float>());
    const Grid grid = moment.flow.grid;
    const float3 place = float3(index) + 0.5F;
    const float3 point = grid.point(place);
    const simulation_fluid_parameters fluid = numbers_at(step, rows, grid, point, flow_followed != 0U).fluid;
    const float3 current = moment.flow(place);
    const float3 load = loads.read(index).rgb;
    const float moved = moment.heaviness(loads).yielding(load.xz) / step.air.density;
    const auto toward = [&](const float rate, const float3 wanted) { return -expm1(-rate * step.interval) / step.interval * (wanted - current); };
    const float4 own(confined(moment, fluid.confinement, vorticity, place) + toward(fluid.drag, moment.flow.outside(place).xyz), load.y / step.interval);
    const float4 driven = fold_feeds(step, rows, grid, point, flow_followed != 0U, own, [&](const Fed& fed, const float4 summed) {
        const simulation_fluid_source source = fed.feed.source;
        const float active = fed.feed.active;
        const float3 pushing = -expm1(-source.push * active) * (streaming(source, grid, point, step.time) - current) + active * moved * float3(source.force);
        return summed + fed.share / step.interval * float4(pushing, active * source.expansion);
    });
    const auto counted = [&] {
        constexpr float most = 8.0F;
        const bool open = metal::is_null_texture(faces) || faces.read(index).w > 0.0F;
        const int swelled = metal::simd_sum(open ? int(metal::rint(metal::clamp(driven.w * step.interval, -most, most) * balance_steps)) : 0);
        const uint cells = metal::simd_sum(uint(open));
        const auto added = [&] {
            add_wide(balance.swelled, long(swelled));
            metal::atomic_fetch_add_explicit(reinterpret_cast<device metal::atomic_uint*>(&balance.cells), cells, metal::memory_order_relaxed);
        };
        metal::simd_is_first() ? added() : void();
    };
    acceleration.write(driven, index);
    step.sealed != 0U ? counted() : void();
}

// --- [VELOCITY]

[[kernel]] void simulation_velocity_predict(metal::texture3d<float, metal::access::write> predicted [[texture(0)]],
    const metal::texture3d<float> velocity [[texture(1)]],
    const metal::texture3d<float> faces [[texture(2)]],
    const metal::texture3d<float> path [[texture(3)]],
    constant simulation_fluid_frame& step [[buffer(0)]]) {
    const uint3 index = grid_index();
    const Flow flow = Moment::of(step, velocity, path, faces).flow;
    const Flow transport{flow.grid, velocity, faces, flow.column};
    const auto carried = [&](const uint axis) { return transport.component(flow.departed(float3(index) + 0.5F - 0.5F * float3(axis_unit(axis)), step.interval), axis); };
    predicted.write(float4(along_axes(carried), 0.0F), index);
}

static inline auto capillary(const Grid grid, const metal::texture3d<float, metal::access::read> skin, const metal::texture3d<float, metal::access::read> loads, const int3 cell) -> float4 {
    const float4 own = skin.read(uint3(cell));
    const auto near = [&](const int3 offset) { return grid.beside(cell, offset, own, [&](const int3 at) { return skin.read(uint3(at)); }); };
    const float3 divergence = along_axes([&](const uint axis) { return near(axis_unit(axis))[axis] - near(-axis_unit(axis))[axis]; }) / (2.0F * grid.spacing);
    const float3 slope = volume_slope(grid.spacing, [&](const int3 offset) { return near(offset).w; });
    const float3 change = volume_slope(grid.spacing, [&](const int3 offset) { return grid.beside(cell, offset, loads.read(uint3(cell)).w, [&](const int3 at) { return loads.read(uint3(at)).w; }); });
    const float3 shear = metal::length(change) * (slope - metal::dot(slope, own.xyz) * own.xyz);
    return float4(shear, -own.w * metal::dot(divergence, 1.0F));
}

[[kernel]] void simulation_velocity(metal::texture3d<float, metal::access::write> output [[texture(0)]],
    metal::texture3d<float, metal::access::write> source [[texture(1)]],
    metal::texture3d<float, metal::access::write> drains [[texture(2)]],
    const metal::texture3d<float> velocity [[texture(3)]],
    const metal::texture3d<float> faces [[texture(4)]],
    const metal::texture3d<float> predicted [[texture(5)]],
    const metal::texture3d<float> acceleration [[texture(6)]],
    const metal::texture3d<float, metal::access::read> loads [[texture(7)]],
    const metal::texture3d<float> walls [[texture(8)]],
    const metal::texture3d<float> path [[texture(9)]],
    const metal::texture3d<float, metal::access::read> skin [[texture(10)]],
    constant simulation_fluid_frame& step [[buffer(0)]],
    const device uchar* const rows [[buffer(1)]]) {
    const uint3 index = grid_index();
    const Moment moment = Moment::of(step, velocity, path, faces);
    const float sharpness = step.numbers.fluid.sharpness;
    const Flow flow = moment.flow;
    const Heaviness heaviness = moment.heaviness(loads);
    const Flow carried{flow.grid, predicted, faces, flow.column};
    const simulation_mixture mixture = step.mixture;
    const bool taut = !metal::is_null_texture(skin);
    const float4 pull = taut ? capillary(flow.grid, skin, loads, int3(index)) : float4(0.0F);
    const float share = mixture.density > 0.0F ? loads.read(index).w : 0.0F;
    const auto advanced = [&](const uint axis) {
        const float3 half_step = 0.5F * float3(axis_unit(axis));
        const float3 place = float3(index) + 0.5F - half_step;
        const float3 across = flow.grid.coordinate(place);
        const float forward = predicted.read(index)[axis];
        const auto corrected = [&] {
            const float returned = carried.component(flow.departed(place, -step.interval), axis);
            const float3 origin = flow.departed(place, step.interval);
            const auto range = limited(flow.grid, origin + half_step, [&](const int3 at) { return velocity.read(uint3(at))[axis]; });
            const float sharpened = range.clamped(metal::fma(0.5F * sharpness, velocity.read(index)[axis] - returned, forward));
            return flow.grid.enclosed(origin) < 1.0F ? forward : sharpened;
        };
        const float settled = sharpness > 0.0F ? corrected() : forward;
        const simulation_fluid_parameters fluid = numbers_at(step, rows, flow.grid, flow.grid.point(place), flow_followed != 0U).fluid;
        const float2 weight = heaviness.surplus(int3(index), axis);
        const float other = mixture.density > 0.0F ? flow.grid.beside(int3(index), -axis_unit(axis), share, [&](const int3 at) { return loads.read(uint3(at)).w; }) : 0.0F;
        const auto tension = [&] {
            const float4 before = flow.grid.beside(int3(index), -axis_unit(axis), pull, [&](const int3 at) { return capillary(flow.grid, skin, loads, at); });
            const float4 mean = 0.5F * (before + pull);
            return (mean.w * (share - other) / flow.grid.spacing[axis] + mean[axis]) * heaviness.yielding(weight) / step.air.density;
        };
        const float lifted = heaviness.lift(fluid, weight)[axis] + (taut ? tension() : 0.0F);
        const float driven = metal::fma(step.interval, acceleration.sample(grid_linear, across)[axis] + lifted, settled);
        const float resistance = metal::is_null_texture(walls) ? 0.0F : walls.sample(grid_linear, across).w;
        const auto screened = [&] {
            const float wall = walls.read(index)[axis];
            const float speed = metal::length(flow(place) - walls.sample(grid_linear, across).xyz);
            return wall + (driven - wall) / metal::fma(step.interval * resistance, speed, 1.0F);
        };
        const float strain = mixture.shear > 0.0F || mixture.second_shear > 0.0F ? flow.strain(place) : 0.0F;
        const auto thinned = [&](const float rate, const float power) {
            const float relative = safe_div(strain, rate);
            return rate > 0.0F ? metal::pow(1.0F + relative * relative, -0.5F * power) : 1.0F;
        };
        const float first = fluid.viscosity * thinned(mixture.shear, mixture.thinning);
        const float second = mixture.viscosity * thinned(mixture.second_shear, mixture.second_thinning);
        return float2(resistance > 0.0F ? screened() : driven, metal::mix(first, second, 0.5F * (share + other)));
    };
    const auto motion = collected<3U>(advanced);
    const float3 speed = along_axes([&](const uint axis) { return motion[axis].x; });
    const auto viscous = [&] {
        const float3 rate = along_axes([&](const uint axis) { return motion[axis].y; });
        const bool3 closed = index == 0U && !flow.grid.joined && !flow.grid.open_below;
        const bool3 blocked = metal::is_null_texture(faces) ? bool3(false) : faces.read(index).xyz <= 0.0F;
        const float3 wall = metal::is_null_texture(walls) ? float3(0.0F) : walls.read(index).xyz;
        const float3 start = metal::select(metal::select(speed, wall, blocked), float3(0.0F), closed);
        const float pin = metal::max(1.0F, metal::dot(flow.grid.steepness(), 1.0F)) / FLT_EPSILON;
        const bool3 mobile = !closed && !blocked && rate > 0.0F;
        const float3 drain = 1.0F / metal::max(metal::select(float3(0.0F), step.interval * rate, mobile), 1.0F / pin);
        const float plates = safe_div(12.0F, mixture.gap * mixture.gap);
        source.write(float4(-start * drain, 0.0F), index);
        drains.write(float4(drain + metal::select(float3(0.0F), float3(plates), mobile), pin), index);
        output.write(float4(start, 0.0F), index);
    };
    metal::is_null_texture(source) ? output.write(dithered(float4(speed, 0.0F), uint4(index, 0U), step.turn), index) : viscous();
}

// --- [PROJECTION]

[[kernel]] void simulation_divergence(metal::texture3d<float, metal::access::write> source [[texture(0)]],
    const metal::texture3d<float, metal::access::read> velocity [[texture(1)]],
    const metal::texture3d<float, metal::access::read> faces [[texture(2)]],
    const metal::texture3d<float, metal::access::read> walls [[texture(3)]],
    const metal::texture3d<float, metal::access::read> acceleration [[texture(4)]],
    const device simulation_balance& balance [[buffer(0)]],
    constant simulation_fluid_frame& step [[buffer(1)]]) {
    const uint3 index = grid_index();
    const Grid grid = grid_over(step.domain, velocity);
    const int3 cell = int3(index);
    const bool free = metal::is_null_texture(faces);
    const auto passing = [&](const uint3 at, const uint axis) {
        const float flow = velocity.read(at)[axis];
        return free ? flow : metal::mix(walls.read(at)[axis], flow, faces.read(at)[axis]);
    };
    const auto leaving = [&](const uint axis) {
        const int3 next = grid.around(cell + axis_unit(axis));
        const float below = cell[axis] > 0 || grid.joined[axis] || grid.open_below[axis] ? passing(index, axis) : 0.0F;
        const float above = grid.holds(next) ? passing(uint3(next), axis) : grid.open_above[axis] ? velocity.read(index)[axis] : 0.0F;
        return (above - below) / grid.spacing[axis];
    };
    const auto pressed = [&] { return float(wide_sum(balance.swelled)) / (balance_steps * float(metal::max(balance.cells, 1U)) * step.interval); };
    const float swelling = acceleration.read(index).w - (step.sealed != 0U ? pressed() : 0.0F);
    source.write(float4(metal::dot(along_axes(leaving), 1.0F) - swelling), index);
}

[[kernel]] void simulation_weights(metal::texture3d<float, metal::access::write> weights [[texture(0)]],
    metal::texture3d<float, metal::access::write> guess [[texture(1)]],
    const metal::texture3d<float, metal::access::read> loads [[texture(2)]],
    const metal::texture3d<float, metal::access::read> faces [[texture(3)]],
    const metal::texture3d<float, metal::access::read> held [[texture(4)]],
    constant simulation_fluid_frame& step [[buffer(0)]]) {
    const uint3 index = grid_index();
    const int3 cell = int3(index);
    const Heaviness heaviness{grid_over(step.domain, weights), loads, step.even != 0U};
    const float3 open = metal::is_null_texture(faces) ? float3(1.0F) : faces.read(index).xyz;
    const float3 across = along_axes([&](const uint axis) { return heaviness.yielding(heaviness.surplus(cell, axis)); });
    weights.write(float4(open * across, heaviness.yielding(heaviness.surplus(cell))), index);
    metal::is_null_texture(guess) ? void() : guess.write(held.read(index), index);
}

[[kernel]] void simulation_project(metal::texture3d<float, metal::access::write> output [[texture(0)]],
    metal::texture3d<float, metal::access::write> reflected [[texture(1)]],
    const metal::texture3d<float, metal::access::read> velocity [[texture(2)]],
    const metal::texture3d<float, metal::access::read> pressure [[texture(3)]],
    const metal::texture3d<float, metal::access::read> loads [[texture(4)]],
    const metal::texture3d<float, metal::access::read> faces [[texture(5)]],
    const metal::texture3d<float, metal::access::read> walls [[texture(6)]],
    constant simulation_fluid_frame& step [[buffer(0)]]) {
    const uint3 index = grid_index();
    const Grid grid = grid_over(step.domain, velocity);
    const Heaviness heaviness{grid, loads, step.even != 0U};
    const int3 cell = int3(index);
    const float held = pressure.read(index).r;
    const bool free = metal::is_null_texture(faces);
    const auto released = [&](const uint axis) {
        const int3 before = grid.around(cell - axis_unit(axis));
        const bool inside = grid.holds(before);
        const float slope = (inside ? held - pressure.read(uint3(before)).r : 2.0F * held) / grid.spacing[axis];
        const bool open = (inside || grid.open_below[axis]) && (free || faces.read(index)[axis] > 0.0F);
        const auto pushed = [&] { return velocity.read(index)[axis] - heaviness.yielding(heaviness.surplus(cell, axis)) * slope; };
        return open ? pushed() : inside ? walls.read(index)[axis] : 0.0F;
    };
    const float3 projected = along_axes(released);
    output.write(dithered(float4(projected, 0.0F), uint4(index, 1U), step.turn), index);
    const auto bounced = [&] {
        const bool3 closed = index == 0U && !grid.joined && !grid.open_below;
        const bool3 blocked = free ? bool3(false) : faces.read(index).xyz <= 0.0F;
        const float3 turned = metal::select(2.0F * projected - velocity.read(index).xyz, projected, closed || blocked);
        reflected.write(float4(turned, 0.0F), index);
    };
    metal::is_null_texture(reflected) ? void() : bounced();
}

[[kernel]] void simulation_pressure_impulse(metal::texture3d<float, metal::access::read_write> pressure [[texture(0)]], const metal::texture3d<float, metal::access::read> correction [[texture(1)]]) {
    const uint3 index = grid_index();
    pressure.write(2.0F * pressure.read(index) + correction.read(index), index);
}

// --- [MEASURES]

[[kernel]] void simulation_measured(const metal::texture3d<float, metal::access::read> velocity [[texture(0)]],
    const metal::texture3d<float, metal::access::read> acceleration [[texture(1)]],
    const metal::texture3d<float, metal::access::read> loads [[texture(2)]],
    const metal::texture3d<float, metal::access::read> matter [[texture(3)]],
    const metal::texture3d<float, metal::access::read> pressure [[texture(4)]],
    const metal::texture3d<float, metal::access::read> mixture [[texture(5)]],
    device metal::atomic_uint* measures [[buffer(0)]],
    constant simulation_fluid_frame& step [[buffer(1)]]) {
    const uint3 index = grid_index();
    const Moment moment = Moment::of(step, velocity, metal::texture3d<float>(), metal::texture3d<float>());
    const Grid grid = moment.flow.grid;
    const Heaviness heaviness = moment.heaviness(loads);
    const float2 surplus = heaviness.surplus(int3(index));
    const float3 gained = metal::abs(acceleration.read(index).xyz) + metal::abs(heaviness.lift(step.numbers.fluid, surplus));
    const float3 crossed = metal::select(float3(0.0F), (metal::abs(velocity.read(index).xyz) + step.interval * gained) / grid.spacing, grid.cells > 1);
    const float2 observed = block_mean<simulation_most_refinement>(Blocks::between(matter, velocity), index, [&](const uint3 at) {
        const float4 value = matter.read(at);
        const float4 limits = step.sleep * float4(step.air.temperature, 1.0F, step.air.density, 1.0F);
        const float share = metal::is_null_texture(mixture) ? 0.0F : mixture.read(at).r;
        return float2(!present(value), metal::any(metal::abs(value) > limits) || share > step.sleep);
    });
    const bool bounded = present(crossed) && present(pressure.read(index).r) && observed.x == 0.0F;
    const bool active = observed.y > 0.0F || metal::any(crossed * step.interval > step.sleep);
    const auto wake = [&] {
        const uint3 blocks = (uint3(grid.cells) + uint(simulation_block_side - 1)) / uint(simulation_block_side);
        const uint3 at = index / uint(simulation_block_side);
        const uint block = at.x + blocks.x * (at.y + blocks.y * at.z);
        metal::atomic_store_explicit(measures + simulation_measure_count + block, 1U, metal::memory_order_relaxed);
    };
    step.sleep > 0.0F && active ? wake() : void();
    const auto raise = [&](const simulation_measure measure, const float value) {
        const uint most = metal::simd_max(as_type<uint>(value));
        metal::simd_is_first() ? void(metal::atomic_fetch_max_explicit(measures + measure, most, metal::memory_order_relaxed)) : void();
    };
    raise(simulation_measure_crossed, bounded ? metal::dot(crossed, 1.0F) : INFINITY);
    raise(simulation_measure_uneven, metal::abs(surplus.x));
}
