#include "graphics/shading/numerics/fourier.h"
#include "graphics/shading/numerics/special_functions.h"

#include "ocean.h"
#include "shallow_water.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float density = 1000.0F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Sheet {
    Grid grid;
    metal::texture3d<float, metal::access::read> state;
    metal::texture3d<float, metal::access::read> walls;

    auto open(const int3 cell) const -> float4 { return metal::is_null_texture(walls) ? float4(1.0F) : walls.read(uint3(cell)); }

    auto beside(const int3 cell) const -> int3 { return metal::clamp(grid.around(cell), int3(0), grid.cells - 1); }

    auto nearby(const int3 cell) const -> float4 { return state.read(uint3(beside(cell))); }

    auto curvature(const int3 cell) const -> float {
        const float4 here = nearby(cell);
        const auto rise = [&](const uint side, const float held) {
            const float4 other = nearby(cell + side_step(side));
            return held + (other.w > 0.0F ? other.x - here.x : 0.0F) * grid.steepness()[side / 2U];
        };
        return here.w > 0.0F ? fold(Steps<4U>(), 0.0F, rise) : 0.0F;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto discharge(const float speed, const float4 lo, const float4 hi, const float pitch, const float dt) -> float {
    const float4 donor = speed >= 0.0F ? lo : hi;
    const float bottom = metal::max(lo.x - lo.w, hi.x - hi.w);
    const float carried = metal::abs(speed) * metal::max(donor.x - bottom, 0.0F);
    return metal::copysign(metal::min(carried, donor.w * pitch / (4.0F * metal::max(dt, FLT_MIN))), speed);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [DISPERSION]

[[kernel]] void simulation_shallow_split(metal::texture3d<float, metal::access::write> faces [[texture(0)]],
    metal::texture3d<float, metal::access::write> drains [[texture(1)]],
    metal::texture3d<float, metal::access::write> source [[texture(2)]],
    metal::texture3d<float, metal::access::read> state [[texture(3)]],
    metal::texture3d<float, metal::access::read> walls [[texture(4)]],
    constant simulation_shallow_step& step [[buffer(0)]]) {
    const uint3 at = grid_index();
    const Sheet sheet{grid_over(step.domain, state), state, walls};
    const float4 here = state.read(at);
    const auto edge = [&](const uint side) {
        const int3 cell = sheet.grid.around(int3(at) + side_step(side));
        const float4 other = sheet.nearby(cell);
        const float depth = metal::min(here.w, other.w);
        const float share = sheet.open((side & 1U) == 0U ? int3(at) : sheet.beside(cell))[side / 2U];
        const float alpha = sheet.grid.holds(cell) ? share * depth * depth / 3.0F : 0.0F;
        return float2(alpha, alpha * (here.x - other.x) * sheet.grid.steepness()[side / 2U]);
    };
    const auto terms = collected<4U>(edge);
    faces.write(float4(terms[0].x, terms[2].x, 0.0F, 0.0F), at);
    drains.write(float4(1.0F), at);
    source.write(float4(terms[0].y + terms[1].y + terms[2].y + terms[3].y), at);
}

[[kernel]] void simulation_shallow_residual(metal::texture3d<float, metal::access::write> output [[texture(0)]],
    metal::texture3d<float, metal::access::read> high [[texture(1)]],
    metal::texture3d<float, metal::access::read> state [[texture(2)]]) {
    const uint3 at = grid_index();
    output.write(float4(high.read(at).x, state.read(at).yz, 0.0F), at);
}

[[kernel]] void simulation_shallow_transform(metal::texture3d<float, metal::access::write> output [[texture(0)]],
    metal::texture3d<float, metal::access::read> input [[texture(1)]],
    constant uint& axis [[buffer(0)]],
    constant float& sense [[buffer(1)]],
    threadgroup float4* const scratch [[threadgroup(0)]],
    const uint3 local [[thread_position_in_threadgroup]],
    const uint3 lanes [[threads_per_threadgroup]]) {
    const uint row = grid_index().y;
    const auto index = [&](const uint at) { return axis == 0U ? uint3(at, row, 0U) : uint3(row, at, 0U); };
    const uint count = Grid::extent(input)[axis];
    const Fourier_line line{count, {local.x, lanes.x}};
    const auto waves = line(Fourier_line::storage(scratch, count, local.y), sense, [&](const uint at) { return input.read(index(at)); });
    each_share<simulation_ocean_longest_side>(count, line.worker, [&](const uint at) { output.write(sense < 0.0F ? waves(at) / float(count) : waves(at), index(at)); });
}

[[kernel]] void simulation_shallow_airy(
    metal::texture3d<float, metal::access::write> output [[texture(0)]], metal::texture3d<float, metal::access::read> input [[texture(1)]], constant simulation_shallow_step& step [[buffer(0)]]) {
    const uint3 at = grid_index();
    const uint2 count = Grid::extent(input).xy;
    const float2 pitch = float3(step.domain.size).xy / float2(count);
    const float2 angle = math_tau * (float2(at.xy) / float2(count) - metal::select(float2(0.0F), 1.0F, at.xy > count / 2U));
    const float wave = metal::length(angle / pitch);
    const auto pressures = [&] {
        const float4 pair = input.read(at);
        const float2 other = conjugate(input.read(uint3((count - at.xy) % count, 0U)).xy);
        const float2 height = 0.5F * (pair.xy + other);
        const float2 u = complex_product(float2(0.0F, -0.5F), pair.xy - other);
        float2 cosine;
        const float2 sine = metal::sincos(0.5F * angle, cosine);
        const float2 gradient = 2.0F * sine / pitch;
        const float2 slope = -gradient * sine;
        const float2 phase = gradient * cosine;
        const float2 divergence = complex_product(float2(slope.x, phase.x), u) + complex_product(float2(slope.y, phase.y), pair.zw);
        const float square = metal::length_squared(gradient);
        const float dt = step.interval;
        const float damping = -2.0F * step.water.viscosity * wave * wave * dt;
        const float loss = metal::exp(damping);
        const float change = expm1(damping, loss);
        const float2 drag = change * (1.0F + loss) / (dt * square) * divergence;
        const auto band = [&](const float share) {
            const float depth = metal::max(step.water.depth * share, FLT_EPSILON);
            const float omega = simulation_ocean_pulse_of(wave, depth, step.water.tension / density).omega;
            const float pulse = 2.0F * metal::sin(0.5F * omega * dt);
            const float stiffness = (change * change + loss * pulse * pulse) / (dt * dt * square * depth);
            return height * (stiffness - shading_standard_gravity) + drag;
        };
        const auto packed = [&](const float fraction) { return band(fraction) + complex_product(float2(0.0F, 1.0F), band(2.0F * fraction)); };
        return float4(packed(0.125F), packed(0.5F));
    };
    output.write(wave > 0.0F ? pressures() : float4(0.0F), at);
}

// --- [FLOW]

[[kernel]] void simulation_shallow_raise(metal::texture3d<float, metal::access::write> output [[texture(0)]],
    metal::texture3d<float> bed [[texture(1)]],
    metal::texture3d<float> raised [[texture(2)]],
    metal::texture3d<float, metal::access::read> walls [[texture(3)]],
    constant simulation_shallow_step& step [[buffer(0)]]) {
    const uint3 at = grid_index();
    const Grid grid = grid_over(step.domain, output);
    const float3 point = float3(at) + 0.5F;
    const float bottom = pictured(bed, grid, point, float4(-step.water.depth)).x;
    const float3 start = pictured(raised, grid, point, float4(0.0F)).xyz;
    const float share = metal::is_null_texture(walls) ? 1.0F : walls.read(at).w;
    output.write(float4(metal::max(start.x, bottom), start.yz, share * metal::max(start.x - bottom, 0.0F)), at);
}

[[kernel]] void simulation_shallow_flow(metal::texture3d<float, metal::access::write> output [[texture(0)]],
    metal::texture3d<float, metal::access::read> state [[texture(1)]],
    metal::texture3d<float, metal::access::read> walls [[texture(2)]],
    metal::texture3d<float, metal::access::read> moving [[texture(3)]],
    metal::texture3d<float> pressure [[texture(4)]],
    metal::texture3d<float, metal::access::read> waves [[texture(5)]],
    metal::texture3d<float> sea [[texture(6)]],
    constant simulation_shallow_step& step [[buffer(0)]]) {
    const uint3 at = grid_index();
    const Grid grid = grid_over(step.domain, state);
    const Sheet sheet{grid, state, walls};
    const float4 here = state.read(at);
    const float4 share = sheet.open(int3(at));
    const float2 body = metal::is_null_texture(moving) ? float2(0.0F) : moving.read(at).xy;
    const float dt = step.interval;
    const float2 wind(step.water.wind);
    const auto head = [&](const int3 cell, const float4 column) {
        const float load = pictured(pressure, grid, float3(cell) + 0.5F, float4(0.0F)).x / density;
        const auto correction = [&] {
            const float4 bands = waves.read(uint3(cell));
            const float position = metal::clamp(metal::log2(metal::max(column.w, FLT_EPSILON) / metal::max(step.water.depth, FLT_EPSILON)) + 3.0F, 0.0F, 3.0F);
            const uint lo = metal::min(uint(position), 2U);
            return metal::mix(bands[lo], bands[lo + 1U], position - float(lo));
        };
        const float tension = -step.water.tension / density * sheet.curvature(cell);
        return load + (metal::is_null_texture(waves) ? tension : metal::mix(tension, correction(), step.water.dispersion));
    };
    const float load = head(int3(at), here);
    const auto edge = [&](const uint axis) {
        const int3 low = grid.around(int3(at) - axis_unit(axis));
        const bool inside = grid.holds(low);
        const float4 other = inside ? state.read(uint3(low)) : pictured(sea, grid, float3(at) + 0.5F, here);
        const float rise = metal::clamp(here.x - other.x, -other.w, here.w);
        const float h = metal::max(metal::max(here.w, other.w), FLT_EPSILON);
        const float slope = (shading_standard_gravity * rise + load - (inside ? head(low, other) : load)) / grid.spacing[axis];
        const float resistance = shading_standard_gravity * step.water.friction * step.water.friction * metal::length(here.yz) / metal::powr(h, 4.0F / 3.0F);
        const float shear = 0.0013F * 1.225F / density * metal::length(wind) * wind[axis] / h;
        const float driven = (here[axis + 1U] + dt * (shear - slope)) / (1.0F + dt * resistance);
        const float free = !inside && !metal::is_null_texture(sea) ? other[axis + 1U] - dt * slope : driven;
        const float speed = inside || grid.open_below[axis] ? metal::mix(body[axis], free, share[axis]) : 0.0F;
        return float2(discharge(speed, other, here, grid.spacing[axis], dt), speed);
    };
    const float2 x = edge(0U);
    const float2 y = edge(1U);
    output.write(float4(x.x, y.x, x.y, y.y), at);
}

[[kernel]] void simulation_shallow_carry(metal::texture3d<float, metal::access::write> output [[texture(0)]],
    metal::texture3d<float, metal::access::read> state [[texture(1)]],
    metal::texture3d<float, metal::access::read> flow [[texture(2)]],
    metal::texture3d<float> bed [[texture(3)]],
    metal::texture3d<float, metal::access::read> walls [[texture(4)]],
    metal::texture3d<float> inflow [[texture(5)]],
    metal::texture3d<float> sea [[texture(6)]],
    constant simulation_shallow_step& step [[buffer(0)]]) {
    const uint3 at = grid_index();
    const Grid grid = grid_over(step.domain, state);
    const Sheet sheet{grid, state, walls};
    const float3 point = float3(at) + 0.5F;
    const float dt = step.interval;
    const float4 here = state.read(at);
    const float4 low = flow.read(at);
    const float4 coast = pictured(sea, grid, point, here);
    const auto gain = [&](const uint side) {
        const uint axis = side / 2U;
        const int3 next = grid.around(int3(at) + side_step(side));
        const bool inside = grid.holds(next);
        const float pitch = grid.spacing[axis];
        const float speed = coast[axis + 1U] + dt * shading_standard_gravity * (here.x - coast.x) / pitch;
        const float outside = grid.open_above[axis] ? discharge(speed, here, coast, pitch, dt) : 0.0F;
        const float4 neighbor = inside ? flow.read(uint3(next)) : float4(0.0F, 0.0F, coast.yz);
        const float amount = ((side & 1U) == 0U ? low[axis] : inside ? -neighbor[axis] : -outside) * dt / pitch;
        return float3(amount, metal::max(amount, 0.0F) * (neighbor.zw - low.zw));
    };
    const float3 change = fold(Steps<4U>(), float3(0.0F), [&](const uint side, const float3 held) { return held + gain(side); });
    const float share = sheet.open(int3(at)).w;
    const float3 source = pictured(inflow, grid, point, float4(0.0F)).xyz;
    const float rain = dt * share * source.x;
    const float loss = dt * share * (step.water.seepage + step.water.evaporation);
    const float depth = metal::max(here.w + (change.x + rain - loss), 0.0F);
    const float2 momentum = change.yz + metal::max(rain, 0.0F) * (source.yz - low.zw);
    const float2 carried = low.zw + momentum / metal::max(depth + loss, FLT_EPSILON);
    const float bottom = pictured(bed, grid, point, float4(-step.water.depth)).x;
    const float level =
        share >= 1.0F && metal::abs(here.w - metal::max(here.x - bottom, 0.0F)) <= FLT_EPSILON * here.w ? metal::max(bottom, here.x + (depth - here.w)) : bottom + depth / metal::max(share, 0.125F);
    output.write(float4(level, depth > 0.0F ? carried : float2(0.0F), depth), at);
}
