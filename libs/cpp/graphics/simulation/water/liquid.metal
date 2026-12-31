#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/grid.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "graphics/simulation/domain.h"
#include "graphics/simulation/fields.h"
#include "graphics/simulation/fluids/flow.h"
#include "graphics/simulation/particles/state.h"

#include "liquid.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constant uint liquid_followed [[function_constant(simulation_constant_followed)]];

// --- [TYPES] ---------------------------------------------------------------------------

struct Feed {
    float4 motion;
    float4 dye;
};

struct Pool {
    struct Face {
        float4 fluid;
        float share;
        float wall;
    };

    Grid grid;
    metal::texture3d<float, metal::access::read> volume;
    metal::texture3d<float, metal::access::read> walls;
    metal::texture3d<float, metal::access::read> moving;
    metal::texture2d<float> container;
    float onset;

    auto inside(const int3 cell) const -> bool {
        return grid.holds(cell) && is_open(walls, uint3(cell)) && (metal::is_null_texture(container) || container.sample(tile_linear, grid.coordinate(float3(cell) + 0.5F).xy).x <= 0.0F);
    }

    auto fluid(const int3 cell) const -> float4 { return inside(cell) ? volume.read(uint3(cell)) : float4(0.0F); }

    auto face(const int3 cell, const int3 other, const uint side) const -> Face {
        const uint axis = side / 2U;
        const bool low = (side & 1U) == 0U;
        const auto neighbor = [&] {
            const uint3 at = uint3(low ? cell : other);
            const bool open = inside(other);
            const float share = metal::is_null_texture(walls) ? 1.0F : walls.read(at)[axis];
            const float speed = metal::is_null_texture(moving) ? 0.0F : moving.read(at)[axis];
            return Face{open ? volume.read(uint3(other)) : float4(0.0F), open ? share : 0.0F, speed};
        };
        return grid.holds(other) ? neighbor() : Face{float4(0.0F), float(low ? grid.open_below[axis] : grid.open_above[axis]), 0.0F};
    }

    auto fraction(const float here, const float there) const -> float { return there >= onset ? 1.0F : metal::clamp(safe_div(here - onset, here - there), 0.05F, 1.0F); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto box(constant simulation_liquid_frame& frame) -> Grid { return grid_over(frame.domain, int3(int(frame.cells[0]), int(frame.cells[1]), int(frame.cells[2]))); }

static inline auto bucket(const int3 cell, const int3 size) -> uint { return uint(cell.x) + uint(size.x) * (uint(cell.y) + uint(size.y) * uint(cell.z)); }

static inline auto placed(const simulation_particle parcel, const float before) -> float3 { return float3(parcel.position) - before * float3(parcel.velocity); }

static inline auto born(constant simulation_liquid_frame& frame, const uint id, const float3 point, const float3 speed, const float temperature) -> simulation_particle {
    const Grid grid = box(frame);
    const float volume = grid.spacing.x * grid.spacing.y * grid.spacing.z / frame.matter.rest;
    return {
        .position = packed_float3(point),
        .radius = metal::powr(0.75F * volume / M_PI_F, 1.0F / 3.0F),
        .velocity = packed_float3(speed),
        .before = packed_float3(point),
        .life = INFINITY,
        .density = frame.matter.density,
        .temperature = temperature,
        .number = id
    };
}

static inline auto coast(const metal::texture3d<float> sea, const Grid grid, const float3 place) -> float4 { return sea.sample(tile_linear, float3(grid.coordinate(place).xz, 0.5F)); }

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [SOURCES]

[[kernel]] void simulation_liquid_sources(metal::texture3d<float, metal::access::write> source [[texture(0)]],
    metal::texture3d<float, metal::access::write> color [[texture(1)]],
    metal::texture3d<float> sea [[texture(2)]],
    constant simulation_liquid_frame& frame [[buffer(0)]],
    constant uint& count [[buffer(1)]],
    const device uchar* const rows [[buffer(2)]]) {
    const Grid grid = box(frame);
    const uint3 at = grid_index();
    const float3 point = grid.center(int3(at));
    const auto ocean = [&] {
        const float4 water = coast(sea, grid, float3(at) + 0.5F);
        const bool shore = metal::any(at.xz == 0U || at.xz + 1U == uint2(grid.cells.xz));
        const float share = metal::saturate((water.x - point.y) / grid.spacing.y + 0.5F);
        return Feed{float4(water.yzw, shore || frame.time <= frame.interval ? share : 0.0F), float4(1.0F, 1.0F, 1.0F, 293.15F)};
    };
    const Feed start = metal::is_null_texture(sea) ? Feed{} : ocean();
    const Feed feed = fold_chain<simulation_most_sources>(rows, count, start, [&](const device uchar* const row, const Feed held) {
        const simulation_fluid_source stated = row_record<simulation_fluid_source>(row);
        const auto [entry, amount] =
            liquid_followed != 0U ? row_followed(row, stated, stated.shape, cell_site(grid, point, frame.time, frame.interval)) : Followed_row<simulation_fluid_source>{stated, float4(1.0F)};
        const bool active = frame.time >= entry.active.x && (entry.active.y <= entry.active.x || frame.time <= entry.active.y);
        const float share = active ? occupied(entry.shape, point, grid.narrowest(), amount) : 0.0F;
        return share > held.motion.w ? Feed{float4(float3(entry.velocity), share), float4(float3(entry.matter.color), entry.matter.temperature)} : held;
    });
    source.write(feed.motion, at);
    color.write(feed.dye, at);
}

[[kernel]] void simulation_liquid_seed(
    device simulation_particle* const points [[buffer(0)]], device simulation_liquid_affine* const affine [[buffer(1)]], constant simulation_liquid_frame& frame [[buffer(2)]]) {
    const uint at = grid_index().x;
    const float3 span(frame.span);
    const float3 place = float3(frame.start) + span * unit_draws(at, frame.seed).xyz;
    points[at] = metal::all(span > 0.0F || box(frame).cells == 1) ? born(frame, at, place, float3(0.0F), 293.15F) : simulation_particle{};
    affine[at] = simulation_liquid_affine{.color = packed_float3(1.0F)};
}

[[kernel]] void simulation_liquid_cells(device uint2* const pairs [[buffer(0)]], const device simulation_particle* const points [[buffer(1)]], constant simulation_liquid_frame& frame [[buffer(2)]]) {
    const uint index = grid_index().x;
    const Grid grid = box(frame);
    const simulation_particle point = points[index];
    const float3 uv = grid.coordinate(grid.place(placed(point, frame.before)));
    const int3 cell = metal::min(int3(metal::fract(uv) * float3(grid.cells)), grid.cells - 1);
    pairs[index] = uint2(point.radius > 0.0F ? bucket(cell, grid.cells) : bucket(int3(0, 0, grid.cells.z), grid.cells), index);
}

[[kernel]] void simulation_liquid_births(device uint* const amount [[buffer(0)]],
    const device uint* const starts [[buffer(1)]],
    metal::texture3d<float, metal::access::read> source [[texture(0)]],
    metal::texture3d<float, metal::access::read> walls [[texture(1)]],
    constant simulation_liquid_frame& frame [[buffer(2)]]) {
    const uint3 at = grid_index();
    const uint cell = bucket(int3(at), box(frame).cells);
    const uint wanted = uint(metal::round(frame.matter.rest * source.read(at).w));
    amount[cell] = is_open(walls, at) ? metal::subsat(wanted, starts[cell + 1U] - starts[cell]) : 0U;
}

[[kernel]] void simulation_liquid_fill(device simulation_particle* const points [[buffer(0)]],
    device simulation_liquid_affine* const affine [[buffer(1)]],
    const device simulation_particle* const before [[buffer(2)]],
    const device simulation_liquid_affine* const slopes [[buffer(3)]],
    const device uint2* const order [[buffer(4)]],
    const device uint* const starts [[buffer(5)]],
    const device uint* const sums [[buffer(6)]],
    constant simulation_liquid_frame& frame [[buffer(7)]],
    metal::texture3d<float, metal::access::read> source [[texture(0)]],
    metal::texture3d<float, metal::access::read> dye [[texture(1)]]) {
    const uint index = grid_index().x;
    const uint prior = order[index].y;
    const Grid grid = box(frame);
    const uint count = bucket(int3(0, 0, grid.cells.z), grid.cells);
    const uint active = starts[count];
    const uint rank = index - active;
    const bool add = index >= active && rank < sums[count];
    const auto deposit = [&] {
        const uint cell = partition_point(0U, count, [&](const uint at) { return sums[at + 1U] <= rank; });
        const uint3 at = cell_of(cell, uint3(grid.cells));
        const float4 tint = dye.read(at);
        const float3 point = grid.point(float3(at) + unit_draws(index, frame.seed, as_type<uint>(frame.time)).xyz);
        points[index] = born(frame, index, point, source.read(at).xyz, tint.w);
        affine[index] = simulation_liquid_affine{.color = packed_float3(tint.xyz)};
    };
    const auto keep = [&] {
        points[index] = before[prior];
        affine[index] = slopes[prior];
    };
    add ? deposit() : keep();
}

// --- [PARTICLES_TO_GRID]

[[kernel]] void simulation_liquid_gather(metal::texture3d<float, metal::access::write> volume [[texture(0)]],
    metal::texture3d<float, metal::access::write> dye [[texture(1)]],
    const device simulation_particle* const points [[buffer(0)]],
    const device simulation_liquid_affine* const slopes [[buffer(1)]],
    const device uint2* const order [[buffer(2)]],
    const device uint* const starts [[buffer(3)]],
    constant simulation_liquid_frame& frame [[buffer(4)]]) {
    const Grid grid = box(frame);
    const int3 cell = int3(grid_index());
    const float3 center = grid.center(cell);
    const auto add = [&](const uint place, const Feed held) {
        const uint index = order[place].y;
        const simulation_particle point = points[index];
        const float3 apart = center - placed(point, frame.before);
        const float3 period = float3(grid.cells) * grid.spacing;
        const float3 delta = metal::select(apart, apart - metal::rint(apart / period) * period, grid.joined);
        const float3 offset = delta / grid.spacing;
        const float3 shape = metal::select(metal::max(1.0F - metal::abs(offset), 0.0F), float3(1.0F), grid.cells == 1);
        const float weight = shape.x * shape.y * shape.z;
        const simulation_liquid_affine affine = slopes != nullptr ? slopes[index] : simulation_liquid_affine{};
        const float3 change = along_axes([&](const uint axis) { return metal::dot(float3(affine.slope[axis]), delta); });
        return Feed{held.motion + weight * float4(float3(point.velocity) + change, 1.0F), held.dye + weight * float4(float3(affine.color), point.temperature)};
    };
    const int3 lower = metal::select(metal::max(cell - 1, int3(0)), cell - 1, grid.joined);
    const int3 span = metal::min(metal::select(metal::min(cell + 1, grid.cells - 1), cell + 1, grid.joined) - lower + 1, grid.cells);
    const Feed sum = fold(Steps<9U>(uint(span.y * span.z)), Feed{}, [&](const uint row, const Feed held) {
        const int3 first = grid.around(lower + int3(0, int(row) % span.y, int(row) / span.y));
        const int width = metal::min(span.x, grid.cells.x - first.x);
        const auto read = [&](const int x, const int count, const Feed initial) {
            const uint at = bucket(int3(x, first.yz), grid.cells);
            const uint start = starts[at];
            return fold(Steps<0x7FFFFFFFU>(starts[at + uint(count)] - start), initial, [&](const uint slot, const Feed previous) { return add(slot + start, previous); });
        };
        const Feed part = read(first.x, width, held);
        return width < span.x ? read(0, span.x - width, part) : part;
    });
    const float inverse = safe_div(1.0F, sum.motion.w);
    volume.write(float4(sum.motion.xyz * inverse, sum.motion.w / frame.matter.rest), uint3(cell));
    dye.write(sum.dye * inverse, uint3(cell));
}

// --- [PROJECTION]

[[kernel]] void simulation_liquid_pressure(metal::texture3d<float, metal::access::write> faces [[texture(0)]],
    metal::texture3d<float, metal::access::write> drains [[texture(1)]],
    metal::texture3d<float, metal::access::write> source [[texture(2)]],
    metal::texture3d<float, metal::access::read> volume [[texture(3)]],
    metal::texture3d<float, metal::access::read> walls [[texture(4)]],
    metal::texture3d<float, metal::access::read> moving [[texture(5)]],
    metal::texture2d<float> container [[texture(6)]],
    constant simulation_liquid_frame& frame [[buffer(0)]]) {
    const Grid grid = box(frame);
    const uint3 at = grid_index();
    const int3 cell = int3(at);
    const Pool pool{grid, volume, walls, moving, container, frame.matter.onset};
    const float4 own = pool.fluid(cell);
    const bool liquid = own.w >= pool.onset && own.w > 0.0F;
    const float3 impulse = frame.interval * float3(frame.matter.gravity);
    const auto edge = [&](const uint side) {
        const uint axis = side / 2U;
        const int3 other = grid.around(cell + side_step(side));
        const auto [there, free, wall] = pool.face(cell, other, side);
        const float width = grid.spacing[axis];
        const bool air = there.w < pool.onset;
        const float passing = (air ? own[axis] : 0.5F * (own[axis] + there[axis])) + impulse[axis];
        const float speed = metal::mix(wall, passing, free);
        const float drain = air && grid.holds(other) ? free / (pool.fraction(own.w, there.w) * width * width) : 0.0F;
        const float wet = metal::mix(own.w + metal::cos(frame.matter.contact), there.w, free);
        return grid.cells[axis] > 1 ? float4(air ? 0.0F : free, drain, ((side & 1U) == 0U ? speed : -speed) / width, (own.w - wet) / width) : float4(0.0F);
    };
    const auto terms = collected<6U>(edge);
    const float4 total = terms[0] + terms[1] + terms[2] + terms[3] + terms[4] + terms[5];
    const float jump = frame.interval * frame.matter.tension * total.w / frame.matter.density;
    const float excess = metal::max(own.w - 1.0F, 0.0F);
    faces.write(liquid ? float4(terms[0].x, terms[2].x, terms[4].x, 0.0F) : float4(0.0F), at);
    drains.write(float4(liquid ? total.y : 1.0F), at);
    source.write(liquid ? float4(total.z + total.y * jump, excess, 0.0F, 0.0F) : float4(0.0F), at);
}

[[kernel]] void simulation_liquid_project(metal::texture3d<float, metal::access::write> projected [[texture(0)]],
    metal::texture3d<float, metal::access::write> shift [[texture(1)]],
    metal::texture3d<float, metal::access::read> volume [[texture(2)]],
    metal::texture3d<float, metal::access::read> pressure [[texture(3)]],
    metal::texture3d<float, metal::access::read> walls [[texture(4)]],
    metal::texture3d<float, metal::access::read> moving [[texture(5)]],
    metal::texture2d<float> container [[texture(6)]],
    metal::texture3d<float> sea [[texture(7)]],
    constant simulation_liquid_frame& frame [[buffer(0)]]) {
    const Grid grid = box(frame);
    const uint3 at = grid_index();
    const int3 cell = int3(at);
    const Pool pool{grid, volume, walls, moving, container, frame.matter.onset};
    const float4 own = pool.fluid(cell);
    const float2 here = pressure.read(at).xy;
    const float3 advanced = own.xyz + frame.interval * float3(frame.matter.gravity);

    struct Projection {
        float2 motion;
        float4 diffusion;
    };

    const auto edge = [&](const uint side) {
        const uint axis = side / 2U;
        const int3 other = grid.around(cell + side_step(side));
        const auto [there, free, wall] = pool.face(cell, other, side);
        const float2 beyond = grid.holds(other) ? pressure.read(uint3(other)).xy : float2(0.0F);
        const float pitch = grid.spacing[axis];
        const float2 slope = own.w >= pool.onset ? (here - beyond) * (((side & 1U) == 0U ? -1.0F : 1.0F) / (pitch * pool.fraction(own.w, there.w))) : float2(0.0F);
        const float speed = metal::mix(wall, advanced[axis] + slope.x, free);
        const float rate = there.w > 0.0F ? free / (pitch * pitch) : 0.0F;
        return Projection{float2(speed, slope.y * free), rate * float4(there.xyz - own.xyz, 1.0F)};
    };
    const auto terms = collected<6U>(edge);
    const auto along = [&](const uint axis) { return 0.5F * (terms[2U * axis].motion + terms[2U * axis + 1U].motion); };
    const float3 velocity = along_axes([&](const uint axis) { return along(axis).x; });
    const float3 correction = along_axes([&](const uint axis) { return along(axis).y; });
    const float4 neighbors = unrolled<0, 6>(float4(0.0F), [&](const int side, const float4 held) { return held + terms[uint(side)].diffusion; });
    const float diffusivity = frame.interval * frame.matter.viscosity / frame.matter.density;
    const float3 smoothed = velocity + neighbors.xyz * diffusivity / (1.0F + neighbors.w * diffusivity);
    const bool shore = !metal::is_null_texture(sea) && metal::any(at.xz == 0U || at.xz + 1U == uint2(grid.cells.xz));
    const float3 speed = shore ? coast(sea, grid, float3(at) + 0.5F).yzw : smoothed;
    projected.write(float4(metal::select(float3(0.0F), speed, grid.cells > 1), own.w), at);
    shift.write(float4(metal::clamp(correction, -0.5F * grid.spacing, 0.5F * grid.spacing), 0.0F), at);
}

// --- [GRID_TO_PARTICLES]

[[kernel]] void simulation_liquid_carry(device simulation_particle* const points [[buffer(0)]],
    device simulation_liquid_affine* const slopes [[buffer(1)]],
    const device simulation_particle* const before [[buffer(2)]],
    const device simulation_liquid_affine* const previous [[buffer(3)]],
    const device uint2* const order [[buffer(4)]],
    constant simulation_liquid_frame& frame [[buffer(5)]],
    metal::texture3d<float, metal::access::read> projected [[texture(0)]],
    metal::texture3d<float, metal::access::read> shift [[texture(1)]],
    metal::texture3d<float, metal::access::read> dye [[texture(2)]],
    metal::texture3d<float, metal::access::read> walls [[texture(3)]],
    metal::texture3d<float, metal::access::read> moving [[texture(4)]],
    metal::texture2d<float> container [[texture(5)]]) {
    struct Sample {
        float4 velocity;
        float3 shift;
        float4 dye;
        metal::float3x3 slope;
    };

    const uint index = grid_index().x;
    const uint prior = order[index].y;
    const simulation_particle parcel = before[prior];
    const Grid grid = box(frame);
    const float3 position(parcel.position);
    const float3 place = grid.place(position) - 0.5F;
    const int3 base = int3(metal::floor(place));
    const float3 fraction = metal::fract(place);
    const Sample sum = fold(Steps<8U>(), Sample{}, [&](const uint corner, const Sample held) {
        const int3 side = int3(cell_of(corner, uint3(2U)));
        const int3 cell = metal::clamp(grid.around(base + side), int3(0), grid.cells - 1);
        const float4 value = projected.read(uint3(cell));
        const float3 factor = metal::select(1.0F - fraction, fraction, side > 0);
        const float weight = factor.x * factor.y * factor.z;
        const float3 slope = (2.0F * float3(side) - 1.0F) * factor.yzx * factor.zxy / grid.spacing;
        const metal::float3x3 change(slope * value.x, slope * value.y, slope * value.z);
        return Sample{held.velocity + weight * float4(value.xyz, 1.0F), held.shift + weight * shift.read(uint3(cell)).xyz, held.dye + weight * dye.read(uint3(cell)), held.slope + change};
    });
    const float3 v = sum.velocity.xyz;
    const float3 speed = frame.matter.fastest > 0.0F ? v * metal::min(1.0F, frame.matter.fastest / metal::max(metal::length(v), FLT_MIN)) : v;
    const float3 proposed = grid.place(position + speed * frame.interval + sum.shift);
    const float3 size = float3(grid.cells);
    const float3 wrapped = metal::select(proposed, metal::fract(proposed / size) * size, grid.joined);
    const bool escaped = metal::any((wrapped < 0.0F && grid.open_below) || (wrapped >= size && grid.open_above));
    const float3 low = metal::select(float3(0.5F), float3(0.0F), grid.joined || grid.open_below);
    const float3 high = metal::select(size - 0.5F, size, grid.joined || grid.open_above);
    const float3 clipped = metal::clamp(wrapped, low, high);
    const uint3 at = metal::min(uint3(clipped), uint3(grid.cells - 1));
    const bool hit = !is_open(walls, at);
    const float3 impact = hit && !metal::is_null_texture(moving) ? moving.read(at).xyz : float3(0.0F);
    const float3 reflected = metal::select(speed, -frame.matter.restitution * speed, (wrapped - clipped) * speed > 0.0F);
    const auto collide = [&] {
        const auto read = [&](const float2 p) { return safe_div(container.sample(tile_linear, p / size.xy).x, frame.scale); };
        const float outside = metal::max(read(clipped.xy), 0.0F);
        const float2 normal = safe_normalize(central_difference(read, clipped.xy, 0.5F) / grid.spacing.xy);
        const float2 bounced = reflected.xy - (1.0F + frame.matter.restitution) * metal::max(0.0F, metal::dot(reflected.xy, normal)) * normal;
        return float4(grid.point(clipped).xy - outside * normal, outside > 0.0F ? bounced : reflected.xy);
    };
    const float4 contact = metal::is_null_texture(container) ? float4(grid.point(clipped).xy, reflected.xy) : collide();
    const float3 location = hit ? position : float3(contact.xy, grid.point(clipped).z);
    const float3 velocity = hit ? impact : float3(contact.zw, reflected.z);
    const float rate = 1.0F - metal::exp(-frame.matter.mixing * frame.interval * metal::dot(grid.steepness(), 2.0F));
    const float4 mixed = metal::mix(float4(float3(previous[prior].color), parcel.temperature), sum.dye, rate);
    simulation_particle next = parcel;
    next.position = packed_float3(location);
    next.before = parcel.position;
    next.velocity = packed_float3(velocity);
    next.age += frame.interval;
    next.temperature = mixed.w;
    points[index] = escaped || parcel.radius <= 0.0F ? simulation_particle{} : next;
    const metal::float3x3 slope = sum.slope * frame.matter.spin;
    slopes[index] = simulation_liquid_affine{.slope = {packed_float3(slope[0]), packed_float3(slope[1]), packed_float3(slope[2])}, .color = packed_float3(mixed.xyz)};
}

// --- [SURFACE]

[[kernel]] void simulation_liquid_distance(
    metal::texture3d<float, metal::access::write> output [[texture(0)]], metal::texture3d<float, metal::access::read> volume [[texture(1)]], constant simulation_liquid_frame& frame [[buffer(0)]]) {
    const uint3 at = grid_index();
    const Grid grid = box(frame);
    const auto amount = [&](const int3 step) { return volume.read(uint3(metal::clamp(grid.around(int3(at) + step), int3(0), grid.cells - 1))).w; };
    const float offset = frame.matter.onset - amount(int3(0));
    const float change = metal::length(volume_slope(grid.spacing, amount));
    output.write(float4(offset / metal::max(change, 0.25F * metal::abs(offset) / grid.narrowest() + FLT_MIN)), at);
}

[[kernel]] void simulation_liquid_outline(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture3d<float> distance [[texture(1)]], constant simulation_liquid_frame& frame [[buffer(0)]]) {
    const uint2 at = grid_position();
    const float2 uv = (float2(at) + 0.5F) / float2(output.get_width(), output.get_height());
    output.write(frame.scale * distance.sample(tile_linear, float3(uv, 0.5F)), at);
}
