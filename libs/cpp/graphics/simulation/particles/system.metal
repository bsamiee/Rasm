#include <metal_stdlib>

#include "forces.h"
#include "graphics/scheduling/ordering.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/simulation/domain.h"
#include "graphics/simulation/fluids/flow.h"
#include "solver.h"
#include "sources.h"
#include "state.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Particle_fields {
    Field_textures textures;
    simulation_particle particle;

    auto extent() const -> float2 { return textures.extent(); }

    auto picture(const uint slot) const { return textures.picture(slot); }

    auto placed(const Field_site at, const field_basis basis) const -> Field_site { return textures.placed(at, basis); }

    auto surface(const uint) const { return Field_sample(); }

    template <typename Map>
    auto measured(const Map, const float4 otherwise) const -> Field_sample {
        return Field_sample(otherwise);
    }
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
    const device Texture_picture* pictures;
    float3 size;
    float time;
    float shutter;

    [[gnu::always_inline]] auto taken(const device uchar* const row, const simulation_particle particle) const -> Row_words {
        const device simulation_particle_row& head = *reinterpret_cast<const device simulation_particle_row*>(row);
        const Row_words stored = *reinterpret_cast<const device Row_words*>(row + sizeof(simulation_particle_row));
        const auto driven = [&] {
            const Field_site at({.point = float3(particle.position), .dx = float3(0.0F), .dy = float3(0.0F)}, time, shutter);
            return fields_followed(
                row + head.chain, Field_types<void FIELD_KINDS(FIELD_TYPE_AFTER), simulation_particle_reading>(), at, Particle_fields{{pictures + head.pictures, size.xy}, particle}, stored);
        };
        return head.chain != 0U ? driven() : stored;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto forced(const uint type, const Row_words row, const Particle_flight held, const thread Particle_surroundings& around) -> Particle_flight {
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

[[gnu::always_inline]] inline auto flown(const Particle_rows rows, const uint count, const simulation_particle particle, const float interval, const thread Particle_surroundings& around)
    -> simulation_particle {
    const Grid sides = around.flow.grid;
    const Particle_flight start{.particle = particle, .acceleration = 0.0F, .air = 0.0F, .drag = 0.0F, .warming = 0.0F, .interval = interval};
    const Particle_flight end = fold_chain<simulation_particle_row_limit>(rows.first, count, start, [&](const device uchar* const row, const Particle_flight held) __attribute__((always_inline)) {
        const auto passed = [&]() __attribute__((always_inline)) { return forced(reinterpret_cast<const device simulation_particle_row*>(row)->type, rows.taken(row, held.particle), held, around); };
        return held.done() ? held : passed();
    });
    const float3 place(end.particle.position);
    const bool left = metal::any(((place < 0.0F) & sides.open_below) | ((place > around.size) & sides.open_above));
    simulation_particle next = end.particle;
    next.position = metal::select(place, place - around.size * metal::floor(place / around.size), sides.joined);
    next.age = particle.age + interval;
    next.life = left || !present(place) ? 0.0F : end.particle.life;
    return next;
}

inline auto surroundings(constant simulation_particle_frame& frame, const Grid_field velocity, const Grid_field faces, const Grid_field walls) -> Particle_surroundings {
    const Grid sides = Grid::of(frame.domain, int3(2));
    const Grid grid = metal::is_null_texture(faces) ? sides : Grid::of(frame.domain, faces);
    return {{grid, velocity, faces, float3(0.0F)}, walls, float3(frame.domain.size), frame.medium, frame.seconds, frame.time, frame.seed, frame.flat != 0U};
}

inline auto rows_at(constant simulation_particle_frame& frame, const device uchar* const rows, const device Texture_picture* const pictures, const uint first) -> Particle_rows {
    return {rows + first, pictures, float3(frame.domain.size), float(frame.seconds) + frame.time, frame.interval};
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [SOURCES]

[[kernel]] void simulation_source_weights(device uint* const weights [[buffer(0)]],
    constant simulation_source_table& table [[buffer(1)]],
    const device simulation_particle_shape_source& source [[buffer(2)]],
    const uint index [[thread_position_in_grid]]) {
    const float3 cell(cell_of(index, uint3(simulation_source_side)));
    const float held = occupied(source.shape, source_cell(source.shape, (cell + 0.5F) / float(simulation_source_side)), source_width(source.shape));
    weights[table.first + index] = uint(metal::saturate(held) * float(table.whole));
}

// --- [LIVING]

[[kernel]] void simulation_particles_call(device simulation_particle_call& call [[buffer(0)]],
    const device simulation_particle_store& store [[buffer(1)]],
    constant simulation_particle_frame& frame [[buffer(2)]],
    constant simulation_particle_batch* const batches [[buffer(3)]]) {
    const uint waited = fold(Steps<simulation_particle_source_limit>(), 0U, [&](const uint source, const uint sum) { return metal::addsat(sum, store.waiting[source]); });
    const uint wanted = fold(Steps<simulation_particle_batch_limit>(frame.batches), waited, [&](const uint batch, const uint sum) { return metal::addsat(sum, batches[batch].count); });
    const uint births = metal::min(wanted, frame.capacity);
    call = {births, frame.overflow == simulation_particle_overflow_oldest ? store.number + births - frame.capacity : store.number - 0x7FFFFFFFU};
}

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void simulation_particles_step(device simulation_particle* const next [[buffer(0)]],
    device uint* const alive [[buffer(1)]],
    const device simulation_particle* const particles [[buffer(2)]],
    const device uint* const order [[buffer(3)]],
    const device simulation_particle_call& call [[buffer(4)]],
    constant uint& living [[buffer(5)]],
    const device uchar* const rows [[buffer(6)]],
    const device Texture_picture* const pictures [[buffer(7)]],
    constant simulation_particle_frame& frame [[buffer(8)]],
    const Grid_field velocity [[texture(0)]],
    const Grid_field faces [[texture(1)]],
    const Grid_field walls [[texture(2)]],
    const uint index [[thread_position_in_grid]]) {
    const auto stepped = [&] {
        const Particle_surroundings around = surroundings(frame, velocity, faces, walls);
        simulation_particle held = particles[order[index]];
        held.before = held.position;
        const simulation_particle moved = flown(rows_at(frame, rows, pictures, 0U), frame.forces, held, frame.interval, around);
        next[index] = moved;
        alive[index] = uint(moved.life > moved.age && int(moved.number - call.ending) >= 0);
    };
    index < living ? stepped() : void();
}

// --- [BIRTHS]

[[kernel]] void simulation_particles_admit(device simulation_particle_births& births [[buffer(0)]],
    device simulation_particle_store& next [[buffer(1)]],
    const device simulation_particle_store& store [[buffer(2)]],
    const device uint* const sums [[buffer(3)]],
    const device simulation_particle_call& call [[buffer(4)]],
    constant simulation_particle_frame& frame [[buffer(5)]],
    constant simulation_particle_batch* const batches [[buffer(6)]]) {
    const uint survivors = sums[store.living];
    const uint room = metal::min(frame.capacity - survivors, call.births);
    const bool waits = frame.overflow == simulation_particle_overflow_wait;
    each(Steps<simulation_particle_source_limit>(), [&](const uint source) { next.waiting[source] = 0U; });
    const uint entries = simulation_particle_source_limit + frame.batches;
    const uint admitted = fold(Steps<simulation_particle_source_limit + simulation_particle_batch_limit>(entries), 0U, [&](const uint entry, const uint before) {
        const bool owed = entry < simulation_particle_source_limit;
        const simulation_particle_batch asked =
            owed ? simulation_particle_batch{.source = entry, .count = store.waiting[entry], .rank = store.number, .first = 0.0F, .spacing = 0.0F} : batches[entry - simulation_particle_source_limit];
        const uint taken = metal::min(asked.count, room - before);
        births.batches[entry] = asked;
        births.starts[entry] = before;
        next.waiting[asked.source] += waits ? asked.count - taken : 0U;
        return before + taken;
    });
    births.starts[entries] = admitted;
    births.count = admitted;
    births.entries = entries;
    births.living = store.living;
    births.survivors = survivors;
    births.number = store.number;
    next.living = survivors + admitted;
    next.number = store.number + admitted;
}

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void simulation_particles_bear(device simulation_particle* const next [[buffer(0)]],
    device uint* const order [[buffer(1)]],
    const device simulation_particle_births& births [[buffer(2)]],
    const device uint* const sums [[buffer(3)]],
    const device uint* const weights [[buffer(4)]],
    constant uint& count [[buffer(5)]],
    const device uchar* const rows [[buffer(6)]],
    const device Texture_picture* const pictures [[buffer(7)]],
    constant simulation_particle_frame& frame [[buffer(8)]],
    const Grid_field velocity [[texture(0)]],
    const Grid_field faces [[texture(1)]],
    const Grid_field walls [[texture(2)]],
    const uint index [[thread_position_in_grid]]) {
    const auto borne = [&] {
        const Particle_surroundings around = surroundings(frame, velocity, faces, walls);
        const uint entry = partition_point(0U, births.entries, [&](const uint at) { return births.starts[at + 1U] <= index; });
        const simulation_particle_batch batch = births.batches[entry];
        const uint within = index - births.starts[entry];
        const uint number = births.number + index;
        const uint ended = births.living - births.survivors;
        const uint slot = index < ended ? partition_point(0U, births.living, [&](const uint at) { return at + 1U - sums[at + 1U] <= index; }) : births.survivors + index;
        const Particle_rows held = rows_at(frame, rows, pictures, frame.sources[batch.source]);
        const device auto& source = *reinterpret_cast<const device simulation_particle_shape_source*>(held.first + sizeof(simulation_particle_row));
        const Particle_origin origin = shape_origin(source, weights, batch.source * simulation_source_cells, batch.rank + within, number);
        const simulation_particle early = Particle_births{source.birth, branch(source.seed, number)}.born(origin, batch.source);
        const auto birth = held.taken(held.first, early).at<simulation_particle_birth>(__builtin_offsetof(simulation_particle_shape_source, birth));
        simulation_particle born = Particle_births{birth, branch(source.seed, number)}.born(origin, batch.source);
        born.number = number;
        next[slot] = flown(rows_at(frame, rows, pictures, 0U), frame.forces, born, metal::max(frame.interval - batch.first - float(within) * batch.spacing, 0.0F), around);
        order[births.survivors + index] = slot;
    };
    index < count ? borne() : void();
}
