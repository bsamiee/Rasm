#include <metal_stdlib>

#include "forces.h"
#include "graphics/effects/particles/sprites.h"
#include "graphics/effects/volumes/froxels.h"
#include "graphics/scheduling/ordering.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/light/media.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/simulation/domain.h"
#include "graphics/simulation/fluids/flow.h"
#include "graphics/simulation/followed_rows.h"
#include "look.h"
#include "solver.h"
#include "sources.h"
#include "state.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Particle_fields {
    Shape_fields within;
    simulation_particle particle;

    auto extent() const -> float2 { return within.extent(); }

    auto picture(const uint slot) const { return within.picture(slot); }

    auto placed(const Field_site at, const field_basis basis) const -> Field_site { return within.placed(at, basis); }

    auto surface(const uint number) const { return within.surface(number); }

    template <typename Map>
    auto measured(const Map map, const float4 otherwise) const -> Field_sample {
        return within.measured(map, otherwise);
    }
};

static inline auto textures_of(const thread Particle_fields& host) -> Field_textures { return host.within.textures; }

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

    [[gnu::always_inline]] auto taken(const device uchar* const row, const simulation_particle particle, const simulation_shape shape, const float width = 0.0F) const -> Followed_row<Row_words> {
        const Field_site at({.point = float3(particle.position), .dx = float3(width, 0.0F, 0.0F), .dy = float3(0.0F, width, 0.0F)}, time, shutter);
        return row_followed(
            row, row_record<Row_words>(row), Field_types<void FIELD_KINDS(FIELD_TYPE_AFTER), simulation_particle_reading>(), at, 2.0F * float3(shape.extent).xy, [&](const Field_textures textures) {
                return Particle_fields{{textures, shape}, particle};
            });
    }
};

struct Company_buffers {
    const device uint* starts;
    const device uint2* placed;
    const device simulation_particle* particles;
};

struct Cradle {
    Particle_origin origin;
    simulation_shape shape;
    uint source;
    uint seed;
    uint birth;
    float left;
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
        const auto passed = [&]() __attribute__((always_inline)) {
            return forced(reinterpret_cast<const device simulation_row*>(row)->type, rows.taken(row, held.particle, rows.box).record, held, around);
        };
        return held.done() ? held : passed();
    });
    const float3 place = float3(end.particle.position) - sides.origin;
    const bool left = metal::any(((place < 0.0F) & sides.open_below) | ((place > around.size) & sides.open_above));
    simulation_particle next = end.particle;
    next.position = sides.origin + metal::select(place, place - around.size * metal::floor(place / around.size), sides.joined);
    next.age = particle.age + interval;
    next.life = left || !present(place) ? -1.0F : end.particle.life;
    return next;
}

inline auto surroundings(
    constant simulation_particle_frame& frame, const Company_buffers beside, const metal::texture3d<float> velocity, const metal::texture3d<float> faces, const metal::texture3d<float> walls)
    -> Particle_surroundings {
    const Grid sides = Grid::of(frame.domain, int3(2));
    const Grid grid = metal::is_null_texture(faces) ? sides : Grid::of(frame.domain, faces);
    return {
        {frame.company, beside.starts, beside.placed, beside.particles},
        {grid, velocity, faces, float3(0.0F)},
        walls,
        float3(frame.domain.size),
        frame.medium,
        frame.seconds,
        frame.time,
        frame.seed,
        frame.flat != 0U
    };
}

inline auto rows_at(constant simulation_particle_frame& frame, const device uchar* const rows, const uint first) -> Particle_rows {
    return {rows + first, domain_shape(frame.domain), float(frame.seconds) + frame.time, frame.interval};
}

[[gnu::always_inline]] inline auto occasions(constant simulation_particle_frame& frame, const device uchar* const rows, const uint source, const simulation_particle parent) -> Occasions {
    const Particle_rows held = rows_at(frame, rows, frame.sources[source]);
    return {parent, held.taken(held.first, parent, held.box).record.at<simulation_particle_child_source>(), frame.interval};
}

template <typename State, typename Step>
[[gnu::always_inline]] inline auto fold_offspring(const uint sources, const State initial, const Step step) -> State {
    struct Rest {
        State state;
        uint sources;
    };

    const auto next = [&](const uint, const Rest held) __attribute__((always_inline)) { return Rest{step(metal::ctz(held.sources), held.state), held.sources & (held.sources - 1U)}; };
    return fold(Steps<simulation_particle_source_limit>(metal::popcount(sources)), Rest{initial, sources}, next).state;
}

}

// --- [LIGHT]

[[gnu::always_inline]] inline auto scattered(const simulation_particle_sight sight, const Froxel_light arriving, const float2 screen, const float distance, const float3 toward, const float3 normal)
    -> float3 {
    const float3 sun(sight.sun.direction);
    const auto round = [&] {
        const float cosine = metal::clamp(-metal::dot(sun, toward), -1.0F, 1.0F);
        const float angle = metal::acos(cosine);
        const float sphere = 2.0F / 3.0F * M_1_PI_F * M_1_PI_F * (metal::sin(angle) + (M_PI_F - angle) * cosine);
        return sphere * float3(sight.sun.irradiance) + 0.5F * (float3(sight.dome.above) + float3(sight.dome.below));
    };
    const auto flat = [&] {
        const float3 seen = metal::dot(normal, toward) > 0.0F ? -normal : normal;
        const float3 up = metal::any(float3(sight.up) != 0.0F) ? metal::normalize(float3(sight.up)) : float3(0.0F, 1.0F, 0.0F);
        return M_1_PI_F * metal::saturate(metal::dot(sun, seen)) * float3(sight.sun.irradiance) + metal::mix(float3(sight.dome.below), float3(sight.dome.above), 0.5F + 0.5F * metal::dot(up, seen));
    };
    const auto open = [&] { return metal::any(normal != 0.0F) ? flat() : round(); };
    return metal::is_null_texture(arriving.fluence) ? open() : shading::isotropic_phase * arriving(screen, distance).rgb;
}

inline auto glowing(const float temperature) -> float3 {
    const metal_thermal_emitter hot{.temperature = temperature, .optical_depth = 100.0F, .absorption_exponent = 0.0F};
    return temperature > 0.0F ? observed(metal_spectral_quadrature(glowing_light), hot).light() : float3(0.0F);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [SOURCES]

[[kernel]] void simulation_source_weights(
    device uint* const weights [[buffer(0)]], constant simulation_source_table& table [[buffer(1)]], const device uchar* const row [[buffer(2)]], const uint index [[thread_position_in_grid]]) {
    const auto source = row_record<simulation_particle_shape_source>(row);
    const float3 cell(cell_of(index, uint3(simulation_source_side)));
    const float3 point = source_cell(source.shape, (cell + 0.5F) / float(simulation_source_side));
    const float width = source_width(source.shape);
    const Field_site at({.point = point, .dx = float3(width, 0.0F, 0.0F), .dy = float3(0.0F, width, 0.0F)}, table.time, 0.0F);
    const float4 found = row_followed(row, source, source.shape, at).followed;
    weights[table.first + index] = uint(metal::saturate(occupied(source.shape, point, width, found)) * float(table.whole));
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
    device uint* const alive [[buffer(1)]],
    device uint* const children [[buffer(2)]],
    const device simulation_particle* const particles [[buffer(3)]],
    const device uint* const order [[buffer(4)]],
    const device simulation_particle_call& call [[buffer(5)]],
    const device uint* const starts [[buffer(6)]],
    const device uint2* const placed [[buffer(7)]],
    constant uint& living [[buffer(8)]],
    const device uchar* const rows [[buffer(9)]],
    constant simulation_particle_frame& frame [[buffer(10)]],
    const metal::texture3d<float> velocity [[texture(0)]],
    const metal::texture3d<float> faces [[texture(1)]],
    const metal::texture3d<float> walls [[texture(2)]],
    const uint index [[thread_position_in_grid]]) {
    const auto stepped = [&] {
        const Particle_surroundings around = surroundings(frame, {starts, placed, particles}, velocity, faces, walls);
        const simulation_particle before = particles[order[index]];
        const simulation_particle held = with<&simulation_particle::before>(before, before.position);
        const simulation_particle moved = flown(rows_at(frame, rows, 0U), frame.forces, held, frame.interval, around);
        const bool lives = moved.life > moved.age && int(moved.number - call.ending) >= 0;
        const auto given = [&](const uint source, const uint sum) __attribute__((always_inline)) { return metal::addsat(sum, occasions(frame, rows, source, held).count(!lives)); };
        const uint wanted = moved.life < 0.0F ? 0U : fold_offspring(frame.offspring, 0U, given);
        next[index] = moved;
        alive[index] = uint(lives);
        frame.offspring != 0U ? void(children[index] = metal::min(wanted, 0xFFFFFFFFU / frame.capacity)) : void();
    };
    index < living ? stepped() : void();
}

// --- [BIRTHS]

[[kernel]] void simulation_particles_admit(device simulation_particle_births& births [[buffer(0)]],
    device simulation_particle_store& next [[buffer(1)]],
    const device simulation_particle_store& store [[buffer(2)]],
    const device uint* const sums [[buffer(3)]],
    const device uint* const children [[buffer(4)]],
    const device simulation_particle_call& call [[buffer(5)]],
    constant simulation_particle_frame& frame [[buffer(6)]],
    constant simulation_particle_batch* const batches [[buffer(7)]]) {
    const uint survivors = sums[store.living];
    const uint free = frame.capacity - survivors;
    const uint room = metal::min(free, call.births);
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
    const uint count = admitted + metal::min(frame.offspring != 0U ? children[store.living] : 0U, free - admitted);
    births.starts[entries] = admitted;
    births.starts[entries + 1U] = count;
    births.count = count;
    births.entries = entries + 1U;
    births.living = store.living;
    births.survivors = survivors;
    births.number = store.number;
    next.living = survivors + count;
    next.number = store.number + count;
}

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void simulation_particles_bear(device simulation_particle* const next [[buffer(0)]],
    device uint* const order [[buffer(1)]],
    const device simulation_particle_births& births [[buffer(2)]],
    const device uint* const sums [[buffer(3)]],
    const device uint* const children [[buffer(4)]],
    const device uint* const weights [[buffer(5)]],
    const device simulation_particle* const particles [[buffer(6)]],
    const device uint* const before [[buffer(7)]],
    const device uint* const starts [[buffer(8)]],
    const device uint2* const placed [[buffer(9)]],
    constant uint& count [[buffer(10)]],
    const device uchar* const rows [[buffer(11)]],
    constant simulation_particle_frame& frame [[buffer(12)]],
    const metal::texture3d<float> velocity [[texture(0)]],
    const metal::texture3d<float> faces [[texture(1)]],
    const metal::texture3d<float> walls [[texture(2)]],
    const uint index [[thread_position_in_grid]]) {
    const auto borne = [&] {
        const Particle_surroundings around = surroundings(frame, {starts, placed, particles}, velocity, faces, walls);
        const Particle_rows forces = rows_at(frame, rows, 0U);
        const uint entry = partition_point(0U, births.entries, [&](const uint at) { return births.starts[at + 1U] <= index; });
        const uint within = index - births.starts[entry];
        const uint number = births.number + index;
        const uint ended = births.living - births.survivors;
        const uint slot = index < ended ? partition_point(0U, births.living, [&](const uint at) { return at + 1U - sums[at + 1U] <= index; }) : births.survivors + index;

        const auto emitted = [&]() __attribute__((always_inline)) {
            const simulation_particle_batch batch = births.batches[entry];
            const Particle_rows held = rows_at(frame, rows, frame.sources[batch.source]);
            const auto source = row_record<simulation_particle_shape_source>(held.first);
            const uint outline = metal::popcount(~frame.offspring & ((1U << batch.source) - 1U));
            const float width = metal::max(0x1p-10F * source_width(source.shape), FLT_MIN);
            const auto inside = [&](const float3 place) __attribute__((always_inline)) {
                const simulation_particle there{.position = place, .number = number, .source = ushort(batch.source)};
                return occupied(source.shape, place, width, held.taken(held.first, there, source.shape, source_width(source.shape)).followed);
            };
            return Cradle{
                shape_origin(source, weights, outline * uint(simulation_source_cells), batch.rank + within, number, inside),
                source.shape,
                batch.source,
                source.seed,
                __builtin_offsetof(simulation_particle_shape_source, birth),
                metal::max(frame.interval - batch.first - float(within) * batch.spacing, 0.0F)
            };
        };
        const auto handed = [&]() __attribute__((always_inline)) {
            struct Asked {
                Occasions occasion;
                uint source;
                uint child;
                bool found;
            };

            const uint rank = partition_point(0U, births.living, [&](const uint at) { return children[at + 1U] <= within; });
            const simulation_particle known = particles[before[rank]];
            const simulation_particle parent = with<&simulation_particle::before>(known, known.position);
            const bool ends = sums[rank + 1U] == sums[rank];
            const auto sought = [&](const uint source, const Asked held) __attribute__((always_inline)) {
                const Occasions occasion = held.found ? held.occasion : occasions(frame, rows, source, parent);
                const uint given = occasion.count(ends);
                return held.found ? held : held.child < given ? Asked{occasion, source, held.child, true} : Asked{occasion, source, held.child - given, false};
            };
            const Asked asked = fold_offspring(frame.offspring, Asked{{}, 0U, within - children[rank], false}, sought);
            const float at = asked.occasion.moment(asked.child);
            return Cradle{
                asked.occasion.origin(flown(forces, frame.forces, parent, at, around)),
                forces.box,
                asked.source,
                asked.occasion.source.seed,
                __builtin_offsetof(simulation_particle_child_source, birth),
                frame.interval - at
            };
        };
        const Cradle cradle = entry + 1U < births.entries ? emitted() : handed();
        const Particle_rows held = rows_at(frame, rows, frame.sources[cradle.source]);
        const auto born = [&](const simulation_particle_birth birth) {
            return with<&simulation_particle::number>(Particle_births{birth, branch(cradle.seed, number), frame.flat != 0U}.born(cradle.origin, cradle.source), number);
        };
        const simulation_particle early = born(row_record<Row_words>(held.first).at<simulation_particle_birth>(cradle.birth));
        const simulation_particle made = born(held.taken(held.first, early, cradle.shape).record.at<simulation_particle_birth>(cradle.birth));
        next[slot] = flown(forces, frame.forces, made, cradle.left, around);
        order[births.survivors + index] = slot;
    };
    index < count ? borne() : void();
}

// --- [SPRITES]

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void simulation_particle_sprites(device effect_sprite* const sprites [[buffer(0)]],
    const device simulation_particle* const particles [[buffer(1)]],
    const device uint* const order [[buffer(2)]],
    constant uint& living [[buffer(3)]],
    const device uchar* const rows [[buffer(4)]],
    constant simulation_particle_shown& shown [[buffer(5)]],
    const metal::texture3d<float> fluence [[texture(0)]],
    const uint index [[thread_position_in_grid]]) {
    const auto drawn = [&] {
        constexpr float probe = 0x1p-10F;
        const simulation_particle particle = particles[order[index]];
        const simulation_particle_sight sight = shown.sight;
        const simulation_shape box = domain_shape(sight.domain);
        const device uchar* const row = rows + shown.first[metal::min(uint(particle.source), shown.looks - 1U)];
        const auto look = Particle_rows{rows, box, shown.time, sight.shutter}.taken(row, particle, box).record.at<simulation_particle_look>();

        const Grid sides = Grid::of(sight.domain, int3(2));
        const float lived = metal::min(sight.interval, particle.age);
        const float3 passed = float3(particle.position) - float3(particle.before);
        const float3 wrapped =
            passed + metal::select(float3(0.0F), float3(sight.domain.size), sides.joined) * metal::rint(safe_div(lived * float3(particle.velocity) - passed, float3(sight.domain.size)));
        const float3 speed = safe_div(wrapped, float3(lived));
        const float exposed = metal::min(sight.shutter, metal::max(particle.age - sight.ahead, 0.0F));

        const metal::float4x4 eye = transform(sight.view.camera.view_to_world);
        const float3 here = float3(particle.position) - sight.ahead * speed;
        const auto seen = [&](const shading_camera_view view, const float3 place) { return camera_pixel(view, float4(place, 1.0F)); };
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
        const auto laid = [&](const float2 axis) {
            const float2 faced = look.faces != 0U && metal::any(way != 0.0F) ? float2(-way.y, way.x) * axis.x - way * axis.y : axis;
            return radius * faced + 0.5F * look.stretch * metal::dot(faced, way) * course;
        };
        const float2 one = laid(float2(across.x, -across.y));
        const float2 two = laid(look.aspect * float2(-upward.x, upward.y));
        const float2 away = width * float2(-across.z, look.aspect * upward.z);
        const float area = one.x * two.y - one.y * two.x;
        const float2 slope = area / metal::max(area * area + 0.25F * radius * radius, FLT_MIN) * (away.x * float2(two.y, -two.x) + away.y * float2(-one.y, one.x));

        const bool round = look.shape == effect_sprite_shape_disc || look.shape == effect_sprite_shape_sphere || look.shape == effect_sprite_shape_gaussian;
        const float3 normal = round ? float3(0.0F) : metal::float3x3(eye[0].xyz, eye[1].xyz, eye[2].xyz) * metal::cross(across, upward);
        const Ray toward = world_ray(sight.view, closed.point);
        const float2 screen = closed.point / extent_of(sight.view.camera.lens);
        const float3 light = float3(look.albedo) * scattered(sight, {fluence, sight.froxels}, screen, metal::distance(here, toward.origin), toward.direction, normal)
                             + look.emissivity * glowing(particle.temperature) + float3(look.light);
        const float age = particle.age - sight.ahead;
        const bool shows = age >= 0.0F && age < particle.life;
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
            .light = shows ? light : float3(0.0F),
            .opacity = shows ? look.opacity : 0.0F
        };
    };
    index < living ? void(sprites[index] = drawn()) : void();
}
