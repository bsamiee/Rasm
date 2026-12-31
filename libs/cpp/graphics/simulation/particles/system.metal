#include <metal_stdlib>

#include "graphics/effects/particles/sprites.h"
#include "graphics/effects/volumes/froxels.h"
#include "graphics/scheduling/ordering.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/light/media.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/simulation/domain.h"
#include "graphics/simulation/fields.h"
#include "graphics/simulation/fluids/flow.h"

#include "forces.h"
#include "look.h"
#include "solver.h"
#include "sources.h"
#include "state.h"

// --- [VALUES] --------------------------------------------------------------------------

constant uint particle_followed [[function_constant(simulation_constant_followed)]];

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Particle_fields {
    Shape_fields within;
    simulation_particle particle;
    simulation_particle_home home;

    auto extent() const -> float2 { return within.extent(); }

    auto picture(const uint slot) const { return within.picture(slot); }

    [[gnu::always_inline]] auto placed(const Field_site at, const field_basis basis) const -> Field_site { return within.placed(at, basis); }
};

struct Row_words {
    uint words[simulation_particle_record_bytes / sizeof(uint)];

    template <typename Record>
    auto at(const uint offset = 0U) const -> Record {
        static_assert(sizeof(Record) <= sizeof(Row_words) && alignof(Record) <= alignof(uint));
        Record record;
        __builtin_memcpy(&record, reinterpret_cast<const thread uchar*>(&words[0]) + offset, sizeof(Record));
        return record;
    }
};

struct Particle_rows {
    const device uchar* first;
    simulation_shape box;
    float time;
    float shutter;

    auto taken(const device uchar* const row, const simulation_particle particle, const simulation_particle_home home, const simulation_shape shape, const float width = 0.0F) const
        -> Followed_row<Row_words>;
};

struct Cradle {
    Particle_origin origin;
    simulation_shape shape;
    uint source;
    uint seed;
    uint birth;
    uint number;
    float left MEANING("Time from its birth to the end of the step");
    float width MEANING("Width over which its controls read a picture, 0 for a point") = 0.0F;
};

struct Newborn {
    simulation_particle particle;
    simulation_particle_home home;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto textures_of(const thread Particle_fields& host) -> Field_textures { return host.within.textures; }

[[gnu::always_inline]] inline auto Particle_rows::taken(
    const device uchar* const row, const simulation_particle particle, const simulation_particle_home home, const simulation_shape shape, const float width) const -> Followed_row<Row_words> {
    const Field_site at({.point = float3(particle.position), .dx = float3(width, 0.0F, 0.0F), .dy = float3(0.0F, width, 0.0F)}, time, shutter);
    const auto stated = row_record<Row_words>(row);
    return particle_followed == 0U ? Followed_row<Row_words>{stated, float4(1.0F)}
                                   : row_followed(row, stated, Field_types<void FIELD_KINDS(FIELD_TYPE_AFTER), simulation_particle_reading>(), at, shape, [&](const Field_textures textures) {
                                         return Particle_fields{{textures, shape}, particle, home};
                                     });
}

inline auto forced(const uint type, const thread Row_words& row, const Particle_flight& held, const thread Particle_surroundings& around) -> Particle_flight {
    switch (simulation_particle_force(type)) {
#define SIMULATION_PARTICLE_FORCED(name) \
    case simulation_particle_force_##name: \
        return row.at<simulation_particle_##name>()(held, around);
        SIMULATION_PARTICLE_FORCES(SIMULATION_PARTICLE_FORCED)
#undef SIMULATION_PARTICLE_FORCED
    case simulation_particle_force_none:
        return held;
    }
}

[[gnu::always_inline]] inline auto flown(
    const Particle_rows rows, const uint count, const simulation_particle particle, const simulation_particle_home home, const float interval, const thread Particle_surroundings& around)
    -> simulation_particle {
    const Grid sides = around.flow.grid;
    const float flying = metal::clamp(particle.life - particle.age, 0.0F, interval);
    const Particle_flight start{.particle = particle, .acceleration = 0.0F, .air = 0.0F, .drag = 0.0F, .warming = 0.0F, .interval = flying};
    const Particle_flight end = fold_chain<simulation_particle_row_limit>(rows.first, count, start, [&](const device uchar* const row, const Particle_flight held) {
        const auto passed = [&]() { return forced(reinterpret_cast<const device simulation_row*>(row)->type, rows.taken(row, held.particle, home, rows.box).record, held, around); };
        return held.done() ? held : passed();
    });
    const float3 place = float3(end.particle.position) - sides.origin;
    const bool left = metal::any(((place < 0.0F) & sides.open_below) | ((place > around.size) & sides.open_above));
    const bool ends = end.done() && !start.done();
    simulation_particle next = end.particle;
    next.position = sides.origin + metal::select(place, place - around.size * metal::floor(place / around.size), sides.joined);
    next.age = particle.age + interval;
    next.life = left || !present(place) ? -1.0F : ends ? particle.age + flying : end.particle.life;
    return next;
}

[[gnu::always_inline]] inline auto surroundings(
    constant simulation_particle_frame& frame, const Particle_company beside, const metal::texture3d<float> velocity, const metal::texture3d<float> faces, const metal::texture3d<float> walls)
    -> Particle_surroundings {
    const Grid sides = grid_over(frame.domain, int3(2));
    const Grid grid = metal::is_null_texture(faces) ? sides : grid_over(frame.domain, faces);
    return {beside, {grid, velocity, faces, &simulation_air_still}, walls, float3(frame.domain.size), frame.medium, frame.start.seconds, frame.start.rest, frame.seed, frame.flat != 0U};
}

inline auto rows_at(constant simulation_particle_frame& frame, const device uchar* const rows, const uint first) -> Particle_rows {
    return {rows + first, domain_shape(frame.domain), frame.start.seconds + frame.start.rest, frame.interval};
}

[[gnu::always_inline]] inline auto occasions(
    constant simulation_particle_frame& frame, const device uchar* const rows, const uint source, const simulation_particle parent, const simulation_particle_home home) -> Occasions {
    const Particle_rows held = rows_at(frame, rows, frame.sources[source].row);
    return {parent, held.taken(held.first, parent, home, held.box).record.at<simulation_particle_child_source>(), frame.interval};
}

inline auto travelled(const simulation_particle particle, const simulation_domain domain, const float interval) -> float3 {
    const float3 size(domain.size);
    const float3 passed = float3(particle.position) - float3(particle.before);
    const float3 turns = metal::rint(safe_div(particle.flown(interval) * float3(particle.velocity) - passed, size));
    return passed + metal::select(float3(0.0F), size, grid_over(domain, int3(2)).joined) * turns;
}

template <typename State, typename Step, typename... Continue>
[[gnu::always_inline]] inline auto fold_sources_of(const uint sources, const State initial, const Step step, const Continue... continuing) -> State {
    struct Rest {
        State state;
        uint sources;
    };

    const auto next = [&](const uint, const thread Rest& held) __attribute__((always_inline)) { return Rest{step(metal::ctz(held.sources), held.state), held.sources & (held.sources - 1U)}; };
    const auto wanted = [&](const thread Rest& held) __attribute__((always_inline)) { return held.sources != 0U && (... && continuing(held.state)); };
    return fold(Steps<simulation_particle_source_limit>(), Rest{initial, sources}, next, wanted).state;
}

inline auto offspring_of(constant simulation_particle_frame& frame, const device uchar* const rows, const simulation_particle parent, const simulation_particle_home home) -> uint {
    const auto given = [&](const uint source, const uint sum) __attribute__((always_inline)) { return metal::addsat(sum, occasions(frame, rows, source, parent, home).count()); };
    return metal::min(fold_sources_of(frame.offspring, 0U, given), 0xFFFFFFFFU / frame.capacity);
}

inline auto free_place(const device simulation_particle_births& births, const device uint* const sums, const uint birth) -> uint {
    const auto before = [&](const uint at) { return at + 1U - metal::subsat(sums[at + 1U], births.evicted) <= birth; };
    return birth < births.living - births.survivors ? partition_point(birth, births.living, before) : births.survivors + birth;
}

[[gnu::always_inline]] inline auto borne(constant simulation_particle_frame& frame, const device uchar* const rows, const Cradle cradle, const thread Particle_surroundings& around) -> Newborn {
    const Particle_rows held = rows_at(frame, rows, frame.sources[cradle.source].row);
    const auto births_of = [&](const Row_words& row) { return Particle_births{row.at<simulation_particle_birth>(cradle.birth), branch(cradle.seed, cradle.number), frame.flat != 0U}; };
    const auto born = [&](const Particle_births given) { return given.born(cradle.origin, cradle.source, cradle.number); };
    const Particle_births plain = births_of(row_record<Row_words>(held.first));
    const auto stated = [&] { return births_of(held.taken(held.first, born(plain), plain.home(cradle.origin), cradle.shape, cradle.width).record); };
    const Particle_births followed = particle_followed != 0U && reinterpret_cast<const device simulation_row*>(held.first)->chain != 0U ? stated() : plain;
    const simulation_particle_home home = followed.home(cradle.origin);
    return {flown(rows_at(frame, rows, 0U), frame.forces, born(followed), home, cradle.left, around), home};
}

}

[[gnu::always_inline]] inline auto scattered(const simulation_particle_sight sight, const Froxel_light arriving, const float2 screen, const float distance, const float3 toward, const float3 normal)
    -> float3 {
    const float3 sun(sight.sun.direction);
    const auto round = [&] {
        const float cosine = metal::clamp(-metal::dot(sun, toward), -1.0F, 1.0F);
        const float angle = metal::acos(cosine);
        const float sphere = 2.0F / 3.0F * M_1_PI_F * M_1_PI_F * (metal::sin(angle) + (M_PI_F - angle) * cosine);
        return sphere * float3(sight.sun.irradiance) + 0.5F * (float3(sight.dome.above) + float3(sight.dome.below));
    };
    const auto flat = [&]() __attribute__((always_inline)) {
        const float3 seen = metal::dot(normal, toward) > 0.0F ? -normal : normal;
        const float3 up = metal::any(float3(sight.up) != 0.0F) ? metal::normalize(float3(sight.up)) : float3(0.0F, 1.0F, 0.0F);
        return M_1_PI_F * metal::saturate(metal::dot(sun, seen)) * float3(sight.sun.irradiance) + metal::mix(float3(sight.dome.below), float3(sight.dome.above), 0.5F + 0.5F * metal::dot(up, seen));
    };
    const auto open = [&]() __attribute__((always_inline)) { return metal::any(normal != 0.0F) ? flat() : round(); };
    return metal::is_null_texture(arriving.fluence) ? open() : graphics::shading::isotropic_phase * arriving(screen, distance).rgb;
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [SOURCES]

[[kernel]] void simulation_source_weights(device uint* const weights [[buffer(0)]], constant simulation_source_table& table [[buffer(1)]], const device uchar* const row [[buffer(2)]]) {
    const uint index = grid_index().x;
    const auto source = row_record<simulation_particle_shape_source>(row);
    const simulation_source_lattice lattice = table.lattice;
    const float3 point = lattice.place(source.shape, lattice.corner(index) + 0.5F);
    const float width = lattice.width(source.shape);
    const Field_site at({.point = point, .dx = float3(width, 0.0F, 0.0F), .dy = float3(0.0F, width, 0.0F)}, table.time, 0.0F);
    const float4 found = particle_followed == 0U ? float4(1.0F) : row_followed(row, source, source.shape, at).followed;
    weights[lattice.first + index] = uint(metal::saturate(occupied(source.shape, point, width, found)) * float(table.whole));
}

[[kernel]] void simulation_grid_moments(device float* const moments [[buffer(0)]], constant simulation_source_table& table [[buffer(1)]], const device uchar* const row [[buffer(2)]]) {
    const uint index = grid_index().x;
    const auto source = row_record<simulation_particle_grid_source>(row);
    const simulation_source_lattice lattice = table.lattice;
    const float3 place = lattice.place(source.shape, lattice.corner(index) + 0.5F);
    const float width = lattice.width(source.shape);
    const uint cell = lattice.first + index;
    const uint field = branch(source.seed, ~cell);
    const simulation_particle there{.position = packed_float3(place), .number = ~cell, .source = ushort(table.source), .kin = ushort(field)};
    const auto held = Particle_rows{row, source.shape, table.time, 0.0F}.taken(row, there, {packed_float3(place), packed_float4(0.0F)}, source.shape, width);
    const float share = occupied(source.shape, place, metal::max(0x1p-10F * width, FLT_MIN), held.followed);
    moments[cell] = share > unit_draws(int4(5, 0, 0, 0), field).x ? metal::max(held.record.at<simulation_particle_grid_source>().moment, 0.0F) : INFINITY;
}

[[kernel]] void simulation_grids_leave(device uint* const leaving [[buffer(0)]], const device float* const moments [[buffer(1)]], constant simulation_particle_frame& frame [[buffer(2)]]) {
    const uint cell = grid_index().x;
    const simulation_instant start = frame.start;
    const simulation_instant until = frame.until;
    leaving[cell] = uint(until.follows(moments[cell]) && !start.follows(moments[cell]));
}

// --- [LIVING]

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void simulation_particles_cells(device uint2* const pairs [[buffer(0)]],
    const device simulation_particle* const particles [[buffer(1)]],
    const device uint* const order [[buffer(2)]],
    constant uint& living [[buffer(3)]],
    constant simulation_particle_frame& frame [[buffer(4)]],
    const uint index [[thread_position_in_grid]]) {
    const auto placed = [&] {
        const uint place = order[index];
        const Neighbor_cells cells{frame.company};
        return uint2(cells.bucket(cells.at(float3(particles[place].position))), place);
    };
    index < living ? void(pairs[index] = placed()) : void();
}

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void simulation_particles_step(device simulation_particle* const next [[buffer(0)]],
    device simulation_particle_home* const next_homes [[buffer(1)]],
    device uint* const alive [[buffer(2)]],
    device metal::atomic_uint* const children [[buffer(3)]],
    const device simulation_particle* const particles [[buffer(4)]],
    const device simulation_particle_home* const homes [[buffer(5)]],
    const device uint* const order [[buffer(6)]],
    const device uint* const starts [[buffer(7)]],
    const device uint2* const placed [[buffer(8)]],
    constant uint& living [[buffer(9)]],
    const device uchar* const rows [[buffer(10)]],
    constant simulation_particle_frame& frame [[buffer(11)]],
    const metal::texture3d<float> velocity [[texture(0)]],
    const metal::texture3d<float> faces [[texture(1)]],
    const metal::texture3d<float> walls [[texture(2)]],
    const uint index [[thread_position_in_grid]]) {
    const bool renews = frame.overflow == simulation_particle_overflow_oldest && frame.offspring != 0U;
    const auto stepped = [&] {
        const Particle_surroundings around = surroundings(frame, {frame.company, starts, placed, particles}, velocity, faces, walls);
        const simulation_particle before = particles[order[index]];
        const simulation_particle_home home = homes[order[index]];
        const simulation_particle held = with<&simulation_particle::before>(before, before.position);
        const auto passing = [&]() { return flown(rows_at(frame, rows, 0U), frame.forces, held, home, frame.interval, around); };
        const simulation_particle moved = before.ended() ? with<&simulation_particle::life>(held, -1.0F) : passing();
        next[index] = moved;
        next_homes[index] = home;
        alive[index] = uint(moved.life >= 0.0F);
        return renews ? offspring_of(frame, rows, moved, home) : 0U;
    };
    const uint requested = index < living ? stepped() : 0U;
    const uint total = renews ? metal::simd_sum(requested) : 0U;
    metal::simd_is_first() && total > 0U ? void(metal::atomic_fetch_add_explicit(children, total, metal::memory_order_relaxed)) : void();
}

// --- [BIRTHS]

[[kernel]] void simulation_particles_admit(device simulation_particle_births& births [[buffer(0)]],
    device simulation_particle_store& next [[buffer(1)]],
    const device simulation_particle_store& store [[buffer(2)]],
    const device uint* const sums [[buffer(3)]],
    const device uint& children [[buffer(4)]],
    const device uint* const leaving [[buffer(5)]],
    constant simulation_particle_frame& frame [[buffer(6)]]) {
    constant simulation_particle_batch* const batches = reinterpret_cast<constant simulation_particle_batch*>(&frame + 1);
    const uint cells = frame.grids != 0U ? leaving[frame.cells] : 0U;
    const Steps<simulation_particle_batch_limit> scheduled(frame.batches);
    const auto waiting = [&](const uint source) { return frame.sources[source].cells[0] != 0U && (frame.grids >> source & 1U) == 0U ? store.waiting[source] : 0U; };
    const uint lasting = sums[store.living];
    const auto renewed = [&] {
        const uint waited = fold(Steps<simulation_particle_source_limit>(), metal::addsat(cells, children), [&](const uint source, const uint sum) { return metal::addsat(sum, waiting(source)); });
        const uint wanted = fold(scheduled, waited, [&](const uint batch, const uint sum) { return metal::addsat(sum, batches[batch].count); });
        return metal::subsat(lasting + metal::min(wanted, frame.capacity), frame.capacity);
    };
    const uint evicted = frame.overflow == simulation_particle_overflow_oldest ? renewed() : 0U;
    const uint survivors = lasting - evicted;
    const uint free = frame.capacity - survivors;
    const bool waits = frame.overflow == simulation_particle_overflow_wait;
    const uint entries = simulation_particle_source_limit + scheduled.count;
    const uint admitted = fold(Steps<simulation_particle_source_limit + simulation_particle_batch_limit>(entries), 0U, [&](const uint entry, const uint before) {
        const auto owed = [&] {
            const uint count = waiting(entry);
            const float spacing = frame.interval / float(metal::max(metal::min(count, free - before), 1U));
            return simulation_particle_batch{.source = entry, .count = count, .rank = store.number, .first = 0.5F * spacing, .spacing = spacing};
        };
        const auto stated = [&]() -> simulation_particle_batch { return batches[entry - simulation_particle_source_limit]; };
        const simulation_particle_batch asked = entry < simulation_particle_source_limit ? owed() : stated();
        const uint taken = metal::min(asked.count, free - before);
        births.batches[entry] = asked;
        births.starts[entry] = before;
        const uint earlier = entry < simulation_particle_source_limit ? 0U : next.waiting[asked.source];
        next.waiting[asked.source] = waits ? metal::addsat(earlier, asked.count - taken) : 0U;
        return before + taken;
    });
    const uint count = admitted + metal::min(cells, free - admitted);
    births.starts[entries] = admitted;
    births.starts[entries + 1U] = count;
    births.places = metal::max(store.living, count);
    births.entries = entries + 1U;
    births.living = store.living;
    births.survivors = survivors;
    births.number = store.number;
    births.evicted = evicted;
    next.living = survivors + count;
    next.number = store.number + count;
}

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void simulation_particles_bear(device simulation_particle* const next [[buffer(0)]],
    device simulation_particle_home* const next_homes [[buffer(1)]],
    device uint* const order [[buffer(2)]],
    const device simulation_particle_births& births [[buffer(3)]],
    const device uint* const sums [[buffer(4)]],
    const device uint* const leaving [[buffer(5)]],
    const device float* const moments [[buffer(6)]],
    const device uint* const weights [[buffer(7)]],
    const device simulation_particle* const particles [[buffer(8)]],
    const device uint* const starts [[buffer(9)]],
    const device uint2* const placed [[buffer(10)]],
    const device uchar* const rows [[buffer(11)]],
    constant simulation_particle_frame& frame [[buffer(12)]],
    const metal::texture3d<float> velocity [[texture(0)]],
    const metal::texture3d<float> faces [[texture(1)]],
    const metal::texture3d<float> walls [[texture(2)]],
    const uint index [[thread_position_in_grid]]) {
    const bool survives = index < births.living && sums[index] >= births.evicted && sums[index + 1U] != sums[index];
    survives ? void(order[sums[index] - births.evicted] = index) : void();
    const auto given = [&] {
        const Particle_surroundings around = surroundings(frame, {frame.company, starts, placed, particles}, velocity, faces, walls);
        const uint entry = partition_point(0U, births.entries, [&](const uint at) { return births.starts[at + 1U] <= index; });
        const uint within = index - births.starts[entry];
        const uint number = births.number + index;
        const uint slot = free_place(births, sums, index);

        const auto emitted = [&]() __attribute__((always_inline)) {
            const simulation_particle_batch batch = births.batches[entry];
            const simulation_source_lattice lattice = frame.sources[batch.source];
            const Particle_rows held = rows_at(frame, rows, lattice.row);
            const auto source = row_record<simulation_particle_shape_source>(held.first);
            const float width = lattice.width(source.shape);
            const auto inside = [&](const float3 place) {
                const simulation_particle there{.position = place, .number = number, .source = ushort(batch.source)};
                return occupied(source.shape, place, metal::max(0x1p-10F * width, FLT_MIN), held.taken(held.first, there, {there.position, packed_float4(0.0F)}, source.shape, width).followed);
            };
            return Cradle{
                shape_origin(source, lattice, weights, batch.rank + within, number, inside),
                source.shape,
                batch.source,
                source.seed,
                __builtin_offsetof(simulation_particle_shape_source, birth),
                number,
                metal::max(frame.interval - batch.first - float(within) * batch.spacing, 0.0F)
            };
        };
        const auto loosened = [&]() __attribute__((always_inline)) {
            const uint cell = partition_point(0U, frame.cells, [&](const uint at) { return leaving[at + 1U] <= within; });
            const uint from = fold_sources_of(frame.grids, 0U, [&](const uint source, const uint held) { return frame.sources[source].first <= cell ? source : held; });
            const simulation_source_lattice lattice = frame.sources[from];
            const auto source = row_record<simulation_particle_grid_source>(rows + lattice.row);
            const simulation_instant start = frame.start;
            return Cradle{
                Particle_origin::within(source.shape, lattice.place(source.shape, lattice.corner(cell - lattice.first) + 0.5F), branch(source.seed, ~cell)),
                source.shape,
                from,
                source.seed,
                __builtin_offsetof(simulation_particle_grid_source, birth),
                ~cell,
                metal::clamp(frame.interval - (start.since(moments[cell]) - start.rest), 0.0F, frame.interval),
                lattice.width(source.shape)
            };
        };
        const Newborn born = borne(frame, rows, entry + 1U < births.entries ? emitted() : loosened(), around);
        next[slot] = born.particle;
        next_homes[slot] = born.home;
        order[births.survivors + index] = slot;
    };
    index < births.starts[births.entries] ? given() : void();
}

// --- [CHILDREN]

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void simulation_particles_give(device uint* const owed [[buffer(0)]],
    const device simulation_particle* const particles [[buffer(1)]],
    const device simulation_particle_home* const homes [[buffer(2)]],
    const device uint* const order [[buffer(3)]],
    constant simulation_particle_brood& before [[buffer(4)]],
    constant uint& living [[buffer(5)]],
    const device uchar* const rows [[buffer(6)]],
    constant simulation_particle_frame& frame [[buffer(7)]],
    const uint index [[thread_position_in_grid]]) {
    const auto asked = [&] { return index < before.elders ? 0U : offspring_of(frame, rows, particles[order[index]], homes[order[index]]); };
    index < living ? void(owed[index] = asked()) : void();
}

[[kernel]] void simulation_particles_share(device simulation_particle_brood& brood [[buffer(0)]],
    device simulation_particle_store& store [[buffer(1)]],
    const device uint* const owed [[buffer(2)]],
    constant simulation_particle_frame& frame [[buffer(3)]]) {
    const uint living = store.living;
    const uint count = metal::min(owed[living], frame.capacity - living);
    brood = {count, living};
    store.living = living + count;
    store.number += count;
}

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void simulation_particles_hand(device simulation_particle* const next [[buffer(0)]],
    device simulation_particle_home* const next_homes [[buffer(1)]],
    device uint* const order [[buffer(2)]],
    const device simulation_particle_births& births [[buffer(3)]],
    const device uint* const sums [[buffer(4)]],
    const device uint* const owed [[buffer(5)]],
    const device simulation_particle* const particles [[buffer(6)]],
    const device uint* const starts [[buffer(7)]],
    const device uint2* const placed [[buffer(8)]],
    constant simulation_particle_brood& brood [[buffer(9)]],
    const device uchar* const rows [[buffer(10)]],
    constant simulation_particle_frame& frame [[buffer(11)]],
    const metal::texture3d<float> velocity [[texture(0)]],
    const metal::texture3d<float> faces [[texture(1)]],
    const metal::texture3d<float> walls [[texture(2)]],
    const uint index [[thread_position_in_grid]]) {
    const auto handed = [&] {
        struct Asked {
            Occasions occasion;
            uint source;
            uint child;
            bool found;
        };

        const uint rank = partition_point(0U, brood.elders, [&](const uint at) { return owed[at + 1U] <= index; });
        const simulation_particle parent = next[order[rank]];
        const simulation_particle_home home = next_homes[order[rank]];
        const auto sought = [&](const uint source, const thread Asked& held) __attribute__((always_inline)) {
            const Occasions occasion = occasions(frame, rows, source, parent, home);
            const uint given = occasion.count();
            return Asked{occasion, source, held.child < given ? held.child : held.child - given, held.child < given};
        };
        const Asked asked = fold_sources_of(frame.offspring, Asked{{}, 0U, index - owed[rank], false}, sought, [](const thread Asked& held) { return !held.found; });
        const float at = asked.occasion.moment(asked.child);
        const uint birth = brood.elders - births.survivors + index;
        const uint slot = free_place(births, sums, birth);
        const Cradle cradle{
            asked.occasion.origin(at, travelled(parent, frame.domain, frame.interval), float4(home.color)),
            domain_shape(frame.domain),
            asked.source,
            asked.occasion.source.seed,
            __builtin_offsetof(simulation_particle_child_source, birth),
            births.number + birth,
            metal::max(parent.age - parent.began(frame.interval) - at, 0.0F)
        };
        const Newborn born = borne(frame, rows, cradle, surroundings(frame, {frame.company, starts, placed, particles}, velocity, faces, walls));
        next[slot] = born.particle;
        next_homes[slot] = born.home;
        order[brood.elders + index] = slot;
    };
    index < brood.count ? handed() : void();
}

// --- [SPRITES]

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void simulation_particle_sprites(device effect_sprite* const sprites [[buffer(0)]],
    const device simulation_particle* const particles [[buffer(1)]],
    const device simulation_particle_home* const homes [[buffer(2)]],
    const device uint* const order [[buffer(3)]],
    constant uint& living [[buffer(4)]],
    const device uchar* const rows [[buffer(5)]],
    constant simulation_particle_shown& shown [[buffer(6)]],
    const metal::texture3d<float> fluence [[texture(0)]],
    const uint index [[thread_position_in_grid]]) {
    const auto drawn = [&] {
        constexpr float probe = 0x1p-10F;
        const simulation_particle particle = particles[order[index]];
        const simulation_particle_sight sight = shown.sight;
        const simulation_shape box = domain_shape(sight.domain);
        const device uchar* const row = rows + shown.first[metal::min(uint(particle.source), shown.looks - 1U)];
        const auto look = Particle_rows{rows, box, shown.time, sight.shutter}.taken(row, particle, homes[order[index]], box).record.at<simulation_particle_look>();

        const float lived = particle.flown(sight.interval);
        const float3 speed = safe_div(travelled(particle, sight.domain, sight.interval), float3(lived));
        const float closes = particle.age - sight.ahead;
        const float opens = metal::max(closes - sight.shutter, 0.0F);
        const float until = metal::min(closes, particle.life);
        const float exposed = metal::max(until - opens, 0.0F);
        const float share = safe_div(exposed, sight.shutter, 1.0F);

        const metal::float4x4 eye = transform(sight.view.camera.view_to_world);
        const float3 here = float3(particle.position) - (metal::min(particle.age, particle.life) - until) * speed;
        const auto seen = [&](const shading_camera_view& view, const float3 place) { return camera_pixel(view, float4(place, 1.0F)); };
        const auto moved = [&](const Projected now, const Projected then) { return present(then.point) && then.depth > 0.0F ? now.point - then.point : float2(0.0F); };
        const Projected closed = seen(sight.view, here);
        const Projected opened = seen(sight.opened, here - exposed * speed);
        const float2 course = safe_div(moved(closed, seen(sight.view, here - lived * speed)), float2(lived));
        const float2 travel = moved(closed, opened);
        const float width = look.size * particle.radius;
        const float radius = width / (probe * closed.depth) * metal::distance(seen(sight.view, here + eye[0].xyz * (probe * closed.depth)).point, closed.point);

        const float3 turned = (2.0F * unit_draws(int4(6, 0, 0, 0), particle.number).xyz - 1.0F) * look.turn;
        const float3 c = metal::cos(turned);
        const float3 s = metal::sin(turned);
        const float3 across(c.z * c.y, s.z * c.y, -s.y);
        const float3 upward(c.z * s.y * s.x - s.z * c.x, s.z * s.y * s.x + c.z * c.x, c.y * s.x);
        const float2 way = safe_normalize(course);
        const auto laid = [&](const float2 axis) __attribute__((always_inline)) {
            const float2 faced = look.faces != 0U && metal::any(way != 0.0F) ? float2(-way.y, way.x) * axis.x - way * axis.y : axis;
            return radius * faced + 0.5F * look.stretch * metal::dot(faced, way) * course;
        };
        const float2 one = laid(float2(across.x, -across.y));
        const float2 two = laid(look.aspect * float2(-upward.x, upward.y));
        const float2 away = width * float2(-across.z, look.aspect * upward.z);
        const float area = wedge(one, two);
        const float2 slope = area / metal::max(area * area + 0.25F * radius * radius, FLT_MIN) * (away.x * float2(two.y, -two.x) + away.y * float2(-one.y, one.x));

        const float3 normal = rounded_sprite(look.shape) ? float3(0.0F) : metal::float3x3(eye[0].xyz, eye[1].xyz, eye[2].xyz) * metal::cross(across, upward);
        const Ray toward = world_ray(sight.view, closed.point);
        const float2 screen = closed.point / extent_of(sight.view.camera.lens);
        const shading_spectrum_thermal hot{.temperature = particle.temperature, .optical_depth = 100.0F, .absorption_exponent = 0.0F};
        const float3 glow = particle.temperature > 0.0F && look.emissivity != 0.0F ? look.emissivity * observed(shading_spectrum_samples(shading_spectrum_samples_glowing), hot).light() : float3(0.0F);
        const float3 light = float3(look.albedo) * scattered(sight, {fluence, sight.froxels}, screen, metal::distance(here, toward.origin), toward.direction, normal) + glow + float3(look.light);
        const bool shows = closes >= 0.0F && opens < particle.life;
        return effect_sprite{
            .place = closed.point,
            .depth = closed.depth,
            .number = particle.number,
            .axes = float4(one, two),
            .slope = slope,
            .blur = 0.0F,
            .softness = look.softness,
            .travel = float3(travel, metal::any(travel != 0.0F) ? closed.depth - opened.depth : 0.0F),
            .shape = look.shape,
            .picture = look.picture,
            .light = shows ? share * light : float3(0.0F),
            .opacity = shows ? share * look.opacity : 0.0F
        };
    };
    index < living ? void(sprites[index] = drawn()) : void();
}
