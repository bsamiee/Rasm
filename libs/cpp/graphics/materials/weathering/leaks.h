#pragma once

#include "deposits.h"
#include "fronts.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(age) material_spring {
    packed_float2 place PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Where water leaves, right and down from the origin of the material: a bolt, or the middle of the lower edge of a ledge");
    float size PARAMETER(parameter_unit_one, 0.01F, 10.0F, "Width and length of its run over those stated") USUAL(0.3F, 2.0F);
    float load PARAMETER(parameter_unit_one, 0.0F, 10.0F, "What it leaves over a full run") USUAL(0.2F, 1.0F);
    float length PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Length of a sill, a gutter or a course, which water leaves at its ends and joints, 0 for one point") USUAL(0.0F, 3.0F);
    float piece PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Distance between two joints of it, 0 for an edge in one piece") USUAL(0.2F, 3.0F);
    float band PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Height of the wall below all of it that stays wet and takes the matter, 0 for none") USUAL(0.0F, 0.15F);
    float fall PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Distance below it at which the next ledge ends its runs, 0 where none does") USUAL(0.0F, 3.0F);
} material_spring;

ROWS(material_spring);

typedef struct SUBJECT(age) material_run {
    float length PARAMETER(parameter_unit_meter, 0.0001F, 100.0F, "Distance a run from the largest sources keeps its load over until it dries, on an upright face") USUAL(0.05F, 3.0F);
    float width PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Half width of that run at its source, beyond the source itself") USUAL(0.001F, 0.01F);
    float spreading PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Half width a run gains down to its end over that distance, most of it near the end") USUAL(0.0F, 0.1F);
    float fall PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction water runs in, 1.5708 down the picture");
    float filling PARAMETER(parameter_unit_year, 0.001F, 500.0F, "Time in which a run builds up");
    float drip PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of the hard lines water gathers into within a run") USUAL(0.0005F, 0.005F);
    float gathering PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the load that goes into them, the rest an even film") USUAL(0.0F, 0.8F);
#ifdef __METAL_VERSION__
    enum { most_steps = 12 };

    auto farthest() const -> float { return 1.5F * length; }

    [[gnu::always_inline]] auto filled(const Dual<2> since) const -> Dual<2> { return filling > 0.0F ? saturating_growth(max(since, 0.0F), filling) / filling : shape_coverage(-since); }

    auto on(const struct Surface_state held) const -> struct Run_course;
    auto below(const Dual<2> down, const Dual<2> aside, const float scale = 1.0F, const float opening = 0.0F, const float stop = 0.0F) const -> Dual<2>;
    auto operator()(const struct Front_ground ground, const struct Surface_state held, const Dual<2> years, const float retention = 0.0F) const -> Dual<2>;
    auto operator()(const material_line_source line, const struct Surface_state held, const Dual<2> years) const -> Dual<2>;
    auto operator()(const material_spring_rows springs, const material_fronts sites, const struct Surface_state held, const Dual<2> years) const -> Dual<2>;
#endif
} material_run;

typedef struct ROLE(wear, 0.3F) SUBJECT(age) material_leaks {
    material_deposit matter MEANING("What the water carries and leaves behind");
    material_fronts sources MEANING("Places it leaks from, the dose being years: drawn ones, and any line stated, as a crack, a joint or a stroke. Failing coats add theirs. Without any, all water of "
                                    "the storm carries the matter");
    float age PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Time the sources have been open, 0 for none");
    material_run run MEANING("Shape the water draws below each");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Thickness left at the source of a full run") USUAL(0.000001F, 0.0005F);
    float retention PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Radius a source must reach before water carries its residue away, 0 for immediate drainage");
    float film PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth of water still running down the middle of a full run, which soaks the wall and feeds what grows there. 0 for a leak that dried")
        USUAL(0.0F, 0.0005F);
    float hanging PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height of the water that stays along an edge that looks down and leaves twice as much there, 0 for none") USUAL(0.0F, 0.006F);
    float passing PARAMETER(
        parameter_unit_meter, 0.0F, 10.0F, "Water the storm before it sends past a meter of width where it leaves most. Less leaves less and far more washes the wall clean. 0 without a storm")
        USUAL(0.0F, 0.05F);
    float slip PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the matter that a closed face as glaze lets go and an open joint holds") USUAL(0.0F, 0.9F);
    packed_float3 up PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Direction that is up, into the face for a soffit drawn flat, 0 for the way the surface stands");
    uint32_t reserved;
    material_spring_rows springs MEANING("Points and ledges it leaks from that somebody chose one by one, beside the drawn ones");
    STAGE
#ifdef __METAL_VERSION__
    auto over(const struct Surface_state held, const struct Surface_state source, const material_fronts opened, const Dual<2> years) const -> struct Surface_state;
#endif
} material_leaks;

static_assert(sizeof(material_spring) == 32U && sizeof(material_run) == 28U && sizeof(material_leaks) == 512U && __builtin_offsetof(material_leaks, springs) == 496U);

#ifdef __METAL_VERSION__

#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/iteration.h"

struct Run_course {
    material_run run MEANING("The run as long as the slope of the face lets it be");
    float2 way MEANING("Way down the face, along the right and the down of the raster");
    float3 down MEANING("That way in the coordinates of the material");
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RUNOFF]

[[gnu::always_inline]] inline auto material_run::on(const Surface_state held) const -> Run_course {
    const auto& around = held.surroundings;
    const float2 pulled = around.along_gravity(bearing(fall));
    const float steep = metal::length(pulled);
    const float2 way = safe_div(pulled, float2(steep), float2(around.rightward, 1.0F) * bearing(fall));
    return {with<&material_run::length>(*this, metal::max(length * steep, width)), way, surface_axes(held.site) * float3(way, 0.0F)};
}

[[gnu::always_inline]] inline auto material_run::below(const Dual<2> down, const Dual<2> aside, const float scale, const float opening, const float stop) const -> Dual<2> {
    const float dry = length * scale;
    const Dual<2> fallen = max(down, 0.0F);
    const Dual<2> half_width = squared(fallen) * (spreading / (stop > 0.0F ? metal::min(stop, dry) : dry)) + metal::length(float2(width * scale, opening));
    const Dual<2> seen = squared(half_width) + length_squared(gradient(aside.without_unresolved_variance())) * (1.0F / 6.0F);
    const Dual<2> left = exp(-(squared(aside) + squared(min(down, 0.0F))) / seen - squared(squared(fallen * (1.0F / dry)))) * half_width / sqrt(seen);
    return stop > 0.0F ? left * shape_coverage(down - stop) : left;
}

[[gnu::always_inline]] inline auto material_run::operator()(const material_line_source line, const Surface_state held, const Dual<2> years) const -> Dual<2> {
    struct Climb {
        float up;
        Dual<2> load;
    };

    const Run_course face = on(held);
    const Dual<2> strength = filled(years - (line.arrival.stated() ? line.arrival(held.site) : Dual<2>()));
    const auto climbed = [&](const uint, const Climb before) {
        const Dual<2> beside = max(line.distance(held.site.shifted(face.down * -before.up)).without_unresolved_variance(), 0.0F);
        return Climb{before.up + metal::max(beside.value, 0.5F * (width + spreading * before.up)), max(before.load, face.run.below(Dual<2>(before.up, held.site.differential(face.down)), beside))};
    };
    const auto traced = [&] { return fold(Steps<most_steps>(), Climb{}, climbed, [&](const Climb before) { return before.up < face.run.farthest(); }).load * strength; };
    return strength.value > 0.0F ? traced() : Dual<2>();
}

[[gnu::always_inline]] inline auto material_run::operator()(const material_spring_rows springs, const material_fronts sites, const Surface_state held, const Dual<2> years) const -> Dual<2> {
    constexpr float pooled = 1.5F;
    const Run_course face = on(held);
    const float2 down = face.down.xy;
    const auto poured = [&](const uint index, const Dual<2> sum) {
        const material_spring spring = springs.first[index];
        const float pieces = spring.length > 0.0F ? metal::max(metal::rint(safe_div(spring.length, spring.piece)), 1.0F) : 0.0F;
        const auto leaked = [&](const Dual_vector<2, 2> at, const Dual<2> before) {
            const Dual<2> fallen = dot(at, down);
            const Dual<2> along = dot(at, float2(down.y, -down.x));
            const float joint = metal::clamp(metal::rint(safe_div(along.value * pieces, spring.length) + 0.5F * pieces), 0.0F, pieces);
            const float open = pieces > 0.0F ? metal::exp2(sites.sites.speed_spread * (unit_draws(index, uint(joint), branch(sites.seed, 5U)).x - 0.5F)) : 1.0F;
            const Dual<2> beside = along + (0.5F - safe_div(joint, pieces)) * spring.length;
            const auto banded = [&] { return exp(-squared(fallen * (1.0F / spring.band))) * shape_coverage(abs(along) - 0.5F * spring.length) * shape_coverage(-fallen) * pooled; };
            return before + face.run.below(fallen, beside, spring.size * open, 0.0F, spring.fall) + (spring.band > 0.0F ? banded() : Dual<2>());
        };
        return sum + over_copies(in_plane(held.site) - float2(spring.place), held.period.length, Dual<2>(), leaked) * spring.load;
    };
    return fold(Steps<field_rows_limit>(springs.count), Dual<2>(), poured) * filled(years);
}

[[gnu::always_inline]] inline auto material_run::operator()(const Front_ground ground, const Surface_state held, const Dual<2> years, const float retention) const -> Dual<2> {
    constexpr float lasting = 0.9064F;
    constexpr float widening = 0.3064F;
    const Run_course face = on(held);
    const material_run run = face.run;
    const Dual<2> exposure = (years * ground.rate).without_unresolved_variance();
    const auto course = Dual_vector<2, 2>::made([&](const int axis) { return held.surroundings.runoff[uint(axis)].field() + held.surroundings.water * face.way[axis]; });
    const Dual<2> flow = ::length(course);
    const auto& field = ground.field;
    const metal::float3x3 raster = surface_axes(held.site);
    const metal::float2x2 toward((raster[0] * field.axes).xy, (raster[1] * field.axes).xy);
    const auto heading = toward * Dual_vector<2, 2>::made([&](const int axis) { return safe_div(course[axis], flow, face.way[axis]); });
    const float3 forward = field.cells(field.axes[0]);
    const float3 sideways = field.cells(field.axes[1]);
    const float3 rate = forward * heading[0].value + sideways * heading[1].value;
    const int lane = highest_lane(metal::abs(rate));
    const int3 beside = lane == 0 ? int3(0, 1, 0) : int3(1, 0, 0);
    const int3 behind = lane == 2 ? int3(0, 1, 0) : int3(0, 0, 1);
    const Dual<2> row_pitch = 1.0F / abs(heading[0] * forward[lane] + heading[1] * sideways[lane]);
    const float mean_speed = field.sites.speed * field.sites.speed_moment(1.0F);
    const float started = ground.started();
    const float longest = run.farthest() * metal::sqrt(safe_div(field.sites.speed * metal::exp2(field.sites.speed_spread), mean_speed, 1.0F));
    const Steps<most_steps> rows(2.0F + metal::ceil(longest / row_pitch.value));
    const Dual<2> pixel = field.footprint();
    const auto drainage_age = [&](const float pace) { return exposure - safe_div(retention, pace); };
    const auto average_load = [&](const float pace) {
        const Dual<2> elapsed = max(drainage_age(pace), 0.0F);
        const auto empty = [&](const float time) { return time > 0.0F ? exp(elapsed * (-1.0F / time)) : Dual<2>(); };
        const Dual<2> waiting = empty(field.sites.delay);
        const float settling = metal::abs(field.sites.delay - filling) > 0.01F * field.sites.delay ? filling : 1.02F * filling;
        const Dual<2> delayed = (waiting - empty(settling)) * safe_div(settling, field.sites.delay - settling);
        const Dual<2> opened = saturating_growth(elapsed * (0.5F * pace), row_pitch);
        const Dual<2> breadth = sqrt(squared(opened) + width * width) * lasting + widening * spreading * run.length;
        return elapsed.value > 0.0F ? saturate(1.0F - waiting - delayed) * breadth * (started * metal::sqrt(M_PI_F) * run.length / (field.cell.x * field.cell.y)) : Dual<2>();
    };
    const uint generations = retention == 0.0F || field.sites.speed > 0.0F ? metal::max(field.sites.generations, 1U) : 0U;
    return fold(Steps<nucleation_generations>(generations), Dual<2>(), [&](const uint generation, const Dual<2> whole) {
        const float size = metal::ldexp(1.0F, -int(generation));
        const Dual<2> mean = average_load(size * mean_speed);
        const Dual<2> visible = frequency_clamp(pixel / size);
        const float3 place = field.place(int(generation));
        const auto resolved = [&] {
            const Dual<2> outline = ground.strayed(int(generation));
            return fold(rows, mean * exp(-squared(squared(row_pitch * ((float(rows.count) - 2.0F) / run.length)))), [&](const uint row, const Dual<2> summed) {
                const int3 center = field.corner(place - (float(row) - 1.0F) * row_pitch.value * rate);
                const auto joined = [&](const uint column, const Dual<2> sum) -> Dual<2> {
                    const Colony spring = ground.colony(int4(center + beside * (int(column % 3U) - 1) + (field.flat ? int3(0) : behind * (int(column / 3U) - 1)), int(generation)));
                    const float scale = size * metal::sqrt(safe_div(spring.pace, size * mean_speed, 1.0F));
                    const Dual<2> drain = spring.outlet + abs(heading[0]) * (float(heading[0].value > 0.0F) - spring.outlet);
                    const Dual<2> along = field.along - spring.origin.x;
                    const Dual<2> x = along + spring.cut.x - (spring.cut.x + spring.cut.y) * drain;
                    const Dual<2> y = field.across - spring.origin.y;
                    const Dual<2> grown = max(exposure - spring.wait, 0.0F) * (spring.pace * max(1.0F + heading[0] * field.carry, 0.0F));
                    const Dual<2> radius = field.sites.raggedness > 0.0F && grown.value > 0.0F ? Front_outline(field.away(along, y, int(generation)), outline).radius(grown) : grown;
                    const Dual<2> down = x * heading[0] + y * heading[1] - saturating_growth(radius, row_pitch * size);
                    const Dual<2> aside = y * heading[0] - x * heading[1];
                    return sum + filled(drainage_age(spring.pace) - spring.wait) * run.below(down, aside, scale, radius.value) * spring.near;
                };
                return fold(Steps<9U>(field.flat ? 3U : 9U), summed, joined);
            });
        };
        return whole + (visible.value > 0.0F ? mix(mean, resolved(), visible) : mean);
    });
}

// --- [RESIDUE]

[[gnu::always_inline]] inline auto material_leaks::over(const Surface_state held, const Surface_state fed, const material_fronts opened, const Dual<2> years) const -> Surface_state {
    constexpr float closed = 0.05F;
    constexpr float parting = 1.2F;
    const float exposure = metal::max(years.value, age);
    const auto left = [&] {
        const float3 facing = metal::any(float3(up) != 0.0F) ? safe_normalize(float3(up)) * float3(-1.0F, -1.0F, 1.0F) : fed.surroundings.facing;
        const Surface_state source = fed.with<&Surface_state::surroundings>(with<&Surface_surroundings::facing>(fed.surroundings, facing));
        const auto& around = source.surroundings;
        const Run_course face = run.on(source);
        const auto spilt = [&](const material_fronts from, const material_spring_rows chosen, const Dual<2> elapsed) {
            const auto poured = [&] {
                const Dual<2> scattered = from.sites.spacing > 0.0F ? run(from.drawn(source), source, elapsed, retention) : Dual<2>();
                return run(chosen, from, source, elapsed) + scattered + (from.line.distance.stated() ? run(from.line, source, elapsed) : Dual<2>());
            };
            return metal::min3(run.length, run.width, elapsed.value) > 0.0F ? poured() : Dual<2>();
        };
        const float lower = metal::saturate(metal::dot(safe_normalize(metric_relief(held.site, held.edge).slope), face.way));
        const Dual<2> hung = hanging > 0.0F && metal::isfinite(held.edge.value) ? exp(min(held.edge, 0.0F) * (1.0F / hanging)) * lower + 1.0F : Dual<2>(1.0F);
        const auto lines = [&] {
            const Dual<2> drawn =
                rough(source.site, metal::mix(float3(run.drip), float3(face.run.length), metal::abs(face.down)), growth_hurst, branch(sources.seed, 3U)).without_unresolved_variance();
            return 1.0F + (exp(drawn * parting - 0.5F * parting * parting) - 1.0F) * (run.gathering * frequency_clamp(source.site.footprint() / run.drip));
        };
        const float transported = metal::max(around.washed - source.deposit, 0.0F);
        const Dual<2> stream = length(around.runoff[0].field(), around.runoff[1].field()) * safe_div(1.0F, passing);
        const float heaped = 1.0F + metal::max(-facing.z, 0.0F) * (safe_div(run.length, face.run.length, 1.0F) - 1.0F);
        const Dual<2> shaped = (run.gathering * run.drip > 0.0F ? lines() : Dual<2>(1.0F)) * (passing > 0.0F ? stream * exp(1.0F - stream) : Dual<2>(1.0F)) * hung * heaped;
        const bool sourced = passing <= 0.0F || springs.count > 0U || sources.sites.spacing > 0.0F || sources.line.distance.stated();
        const Dual<2> prior = (sourced ? spilt(sources, springs, age) : run.filled(age)) * shaped;
        const Dual<2> fresh = spilt(opened, {}, years) * (1.0F - held.oxide) * shaped;
        const Dual<2> load = prior + fresh + transported;
        const float elapsed = safe_div(age * prior.value + years.value * fresh.value + exposure * transported, load.value);
        const Dual<2> depth = max(load * (1.0F - exp(held.opened() * (-1.0F / closed)) * slip) * thickness - held.surroundings.worn, 0.0F);
        const Deposit layer{depth, elapsed, {}, depth.value};
        const Surface_state dried = layer.laid(held.with<&Surface_state::surface>(shade_deposit(held.surface, matter, layer)), matter, 1.0F, held);
        const Dual<2> running = min((prior + fresh).without_unresolved_variance(), 1.0F);
        const auto wetted = [&](const uint axis) -> Differential { return held.surroundings.runoff[axis].field() + running * (film * face.way[int(axis)]); };
        const auto wet = [&] { return with<&Surface_surroundings::runoff>(held.surroundings, metal::array<Differential, 2>{{wetted(0U), wetted(1U)}}); };
        return film > 0.0F ? dried.with<&Surface_state::surroundings, &Surface_state::moisture>(wet(), max(held.moisture.field(), running)) : dried;
    };
    return exposure > 0.0F && metal::max(thickness, film) > 0.0F ? left() : held;
}

[[gnu::always_inline]] inline auto material_leaks::operator()(const Surface_state held) const -> Surface_state { return over(held, held, {}, 0.0F); }

#endif
