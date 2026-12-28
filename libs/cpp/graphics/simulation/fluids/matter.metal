#include "combustion.h"
#include "flow.hxx"
#include "graphics/effects/volumes/steam.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/simulation/domain.h"
#include "matter.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float part_steps = 0x1p20F;

constant uint matter_followed [[function_constant(simulation_constant_followed)]];

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Stained {
    Matter matter;
    float4 stain;
    metal::float2x3 travel = metal::float2x3(0.0F);
};

struct Stains {
    metal::texture3d<float, metal::access::read> color;
    metal::texture3d<float, metal::access::read> age;
    metal::texture3d<float, metal::access::read> origin;
    metal::texture3d<float, metal::access::read> alternate;

    auto read(const uint3 at, const float white = 0.0F) const -> float4 {
        return float4(metal::is_null_texture(color) ? float3(white) : color.read(at).rgb, metal::is_null_texture(age) ? 0.0F : age.read(at).r);
    }

    auto travel(const uint3 at) const -> metal::float2x3 {
        return metal::float2x3(metal::is_null_texture(origin) ? float3(0.0F) : origin.read(at).xyz, metal::is_null_texture(alternate) ? float3(0.0F) : alternate.read(at).xyz);
    }
};

struct Records {
    metal::texture3d<float, metal::access::write> matter;
    metal::texture3d<float, metal::access::write> color;
    metal::texture3d<float, metal::access::write> age;
    metal::texture3d<float, metal::access::write> origin;
    metal::texture3d<float, metal::access::write> alternate;

    auto write(const Stained held, const uint3 at, const uint pass, const uint turn) const -> void {
        const float4 lanes = dithered(held.matter.lanes(), uint4(at, pass), turn);
        const float4 stain = dithered(held.stain, uint4(at.yzx, pass), turn);
        matter.write(lanes, at);
        metal::is_null_texture(color) ? void() : color.write(float4(stain.rgb, lanes.z), at);
        metal::is_null_texture(age) ? void() : age.write(float4(stain.a, lanes.z, 0.0F, 0.0F), at);
        const auto moved = [&](const float3 way, const uint3 place) { return float4(dithered(float4(way, 0.0F), uint4(place, pass), turn).xyz, lanes.z); };
        metal::is_null_texture(origin) ? void() : origin.write(moved(held.travel[0], at.zxy), at);
        metal::is_null_texture(alternate) ? void() : alternate.write(moved(held.travel[1], at.zyx), at);
    }
};

struct Load {
    float4 amounts;
    float4 stain;
    float mass;
    metal::float2x3 travel = metal::float2x3(0.0F);

    static auto of(const Gas gas, const Matter matter, const float4 stain, const metal::float2x3 travel = metal::float2x3(0.0F)) -> Load {
        const float mass = 1.0F / gas.volume(matter);
        return {matter.lanes() * float4(mass, mass, 1.0F, mass), stain, mass, travel};
    }

    auto scaled(const float share) const -> Load { return {share * amounts, share * stain, share * mass, share * travel}; }

    auto joined(const Load other) const -> Load { return {amounts + other.amounts, stain + other.stain, mass + other.mass, travel + other.travel}; }

    auto bent(const Load below, const Load above, const float reach) const -> Load {
        const auto turned = [&](const auto before, const auto own, const auto after) __attribute__((always_inline)) {
            const auto fall = own - before;
            const auto rise = after - own;
            const auto steepest = metal::min(2.0F * metal::min(metal::abs(fall), metal::abs(rise)), 0.5F * metal::abs(fall + rise));
            return own + reach * metal::select(decltype(fall * rise)(0.0F), metal::copysign(steepest, fall), fall * rise > 0.0F);
        };
        return {
            turned(below.amounts, amounts, above.amounts),
            turned(below.stain, stain, above.stain),
            turned(below.mass, mass, above.mass),
            metal::float2x3(turned(below.travel[0], travel[0], above.travel[0]), turned(below.travel[1], travel[1], above.travel[1]))
        };
    }

    auto unpacked(const Matter own, const float filled) const -> Stained {
        return {Matter::of(safe_div(amounts, float4(mass, mass, filled, mass), own.lanes())).bounded(), metal::max(stain / filled, 0.0F), travel * (1.0F / filled)};
    }
};

struct Exchange {
    int3 lower;
    int3 upper;
    float carried;
    float spread;
};

struct Transport {
    Grid fine;
    Flow flow;
    Heaviness heaviness;
    metal::texture3d<float, metal::access::read> provisional;
    metal::texture3d<float, metal::access::read> pressure;
    float interval;
    float diffusion;

    [[gnu::always_inline]] static auto of(constant simulation_fluid_frame& step,
        const Grid fine,
        const metal::texture3d<float> velocity,
        const metal::texture3d<float> faces,
        const metal::texture3d<float, metal::access::read> provisional,
        const metal::texture3d<float, metal::access::read> pressure,
        const metal::texture3d<float, metal::access::read> loads) -> Transport {
        const Moment moment = Moment::of(step, velocity, velocity, faces);
        const float interval = step.interval / float(step.parts);
        return {fine, moment.flow, moment.heaviness(loads), provisional, pressure, interval, interval * step.numbers.fluid.diffusivity};
    }

    auto position(const float3 place) const -> float3 { return place * float3(flow.grid.cells) / float3(fine.cells); }

    auto opened(const int3 cell) const -> bool { return flow.open(position(float3(cell) + 0.5F)) > 0.0F; }

    static auto aperture(const Grid fine, const Flow flow, const float3 place, const uint axis) -> float {
        const float3 shift = 0.5F * float3(axis_unit(axis));
        const float3 face = place * float3(flow.grid.cells) / float3(fine.cells);
        return metal::is_null_texture(flow.faces) ? 1.0F : metal::saturate(flow.faces.sample(grid_linear, flow.grid.coordinate(face + shift))[axis]);
    }

    auto boundary(const int3 cell, const uint axis) const -> Exchange {
        const int3 upper = fine.around(cell);
        const int3 lower = fine.around(cell - axis_unit(axis));
        const bool below = fine.holds(lower);
        const bool above = fine.holds(upper);
        const bool joined = fine.cells[axis] > 1 && (below ? opened(lower) : fine.open_below[axis]) && (above ? opened(upper) : fine.open_above[axis]);
        const auto exchange = [&] {
            const float3 shift = 0.5F * float3(axis_unit(axis));
            const float3 place = position(float3(upper) + 0.5F - shift);
            const float share = above ? aperture(fine, flow, float3(upper) + 0.5F - shift, axis) : 1.0F;
            const auto outlet = [&] {
                const int3 at = metal::min(metal::max(int3(metal::floor(place - shift)), int3(0)), flow.grid.cells - 1);
                return provisional.read(uint3(at))[axis] + heaviness.yielding(heaviness.surplus(at)) * 2.0F * pressure.read(uint3(at)).r / flow.grid.spacing[axis];
            };
            const float carried = share * interval * (above ? flow.component(place, axis) : outlet()) / fine.spacing[axis];
            return Exchange{lower, upper, carried, share * diffusion / (fine.spacing[axis] * fine.spacing[axis])};
        };
        return joined ? exchange() : Exchange{lower, upper, 0.0F, 0.0F};
    }

    auto lost(const int3 cell) const -> float {
        const auto outward = [&](const Exchange met, const float direction) { return metal::max(direction * met.carried, 0.0F) + met.spread; };
        const auto along = [&](const uint axis) { return outward(boundary(cell, axis), -1.0F) + outward(boundary(cell + axis_unit(axis), axis), 1.0F); };
        return metal::dot(along_axes(along), 1.0F);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto supplied(const Fed fed, const float density, const Stained held, const Gas gas) -> Stained {
    const simulation_fluid_source source = fed.feed.source;
    const float active = fed.feed.active;
    const bool toward = source.supply == simulation_supply_toward;
    const simulation_matter given = source.matter;
    const simulation_matter_rates rates = source.rates;
    const float3 color(given.color);
    const float4 speed(rates.temperature, rates.fuel, rates.smoke, rates.products);
    const float4 values(given.temperature - (toward ? gas.air.temperature : 0.0F), given.fuel, given.smoke, given.products);
    const float thin = gas.volume(held.matter);
    const bool total = source.supply == simulation_supply_total;
    const float gained = thin * (total ? density / gas.air.density : fed.share);
    const float4 added = speed * active * float4(fed.share, gained, total ? density : fed.share, gained);
    const float4 portion = toward ? fed.share * -expm1(-speed * active) : added;
    const Matter matter = Matter::of((toward ? 1.0F - portion : float4(1.0F)) * held.matter.lanes() + portion * values).bounded();
    const float4 stain = (toward ? 1.0F - portion.z : 1.0F) * held.stain + float4(portion.z * values.z * color, 0.0F);
    const float dyed = fed.share * -expm1(-rates.color * active);
    return {matter, float4(metal::mix(stain.rgb, matter.smoke * color, dyed), stain.a), (toward ? 1.0F - portion.z : 1.0F) * held.travel};
}

struct Standing {
    Grid fine;
    Gas gas;
    metal::texture3d<float, metal::access::read> matter;
    Stains stains;
    metal::texture3d<float> faces;
    metal::texture3d<float> earlier;
    float rebased;

    auto open(const metal::texture3d<float> field, const int3 cell) const -> bool { return pictured(field, fine, float3(cell) + 0.5F, float4(1.0F)).w > 0.0F; }

    auto stored(const int3 cell) const -> Stained {
        const Matter held = Matter::of(matter.read(uint3(cell)));
        return {with<&Matter::excess>(held, held.excess + rebased), stains.read(uint3(cell), held.smoke), stains.travel(uint3(cell))};
    }

    auto loaded(const int3 cell) const -> Load {
        const Stained held = stored(cell);
        return Load::of(gas, held.matter, held.stain, held.travel);
    }

    auto covered(const int3 cell) const -> bool { return fine.holds(cell) && open(earlier, cell) && !open(faces, cell); }

    auto pushed_out(const int3 cell) const -> Load {
        const auto clear = [&](const int3 beside) { return float(open(faces, beside)); };
        const float ways = fold(Steps<6U>(), 0.0F, [&](const uint side, const float held) { return held + fine.beside(cell, side_step(side), 0.0F, clear); });
        return loaded(cell).scaled(safe_div(1.0F, ways));
    }

    auto operator()(const int3 cell) const -> Stained {
        const Stained own = stored(cell);
        const auto displaced = [&] {
            return fold(Steps<6U>(), Load::of(gas, own.matter, own.stain, own.travel), [&](const uint side, const Load held) {
                const int3 beside = fine.around(cell + side_step(side));
                return covered(beside) ? held.joined(pushed_out(beside)) : held;
            }).unpacked(own.matter, 1.0F);
        };
        return metal::is_null_texture(earlier) ? own : displaced();
    }

    [[gnu::always_inline]] auto delayed(const simulation_fluid_numbers numbers, const Flow flow, const int3 cell, const Matter held) const -> float {
        constexpr float strained_turn = 0.8F;
        constexpr float stillest = 1e-6F;
        constexpr float apart = 4.0F;
        const float own = held.fuel + held.products;
        const auto blend = [&](const int3 way) {
            return fine.beside(cell, way, own, [&](const int3 beside) {
                const float4 lanes = matter.read(uint3(beside));
                return open(faces, beside) ? lanes.y + lanes.w : own;
            });
        };
        const float3 change = 0.5F * along_axes([&](const uint axis) { return blend(axis_unit(axis)) - blend(-axis_unit(axis)); });
        const float uneven = metal::saturate(apart * metal::length(change) / metal::max(own, FLT_MIN));
        const float width = fine.narrowest();
        const float fall = metal::abs(numbers.fluid.buoyancy) * metal::length(float3(numbers.fluid.gravity));
        const float3 place = (float3(cell) + 0.5F) * float3(flow.grid.cells) / float3(fine.cells);
        const float turning = metal::max3(numbers.fluid.diffusivity / (width * width), strained_turn * flow.strain(place), metal::sqrt(0.5F * fall / width));
        return numbers.fuel.mixing * uneven / metal::max(turning, stillest);
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [CHANGE]

[[kernel]] void simulation_matter_part(const metal::texture3d<float, metal::access::read> matter [[texture(0)]],
    const metal::texture3d<float> faces [[texture(1)]],
    device simulation_fluid_part* const parts [[buffer(0)]],
    constant simulation_fluid_frame& step [[buffer(1)]],
    const device uchar* const rows [[buffer(2)]]) {
    const uint3 index = grid_index();
    const Grid fine = grid_over(step.domain, matter);
    const float3 point = fine.center(int3(index));
    const bool open = pictured(faces, fine, float3(index) + 0.5F, float4(1.0F)).w > 0.0F;
    const Field_site at = cell_site(fine, point, step.time, step.interval);
    fold_chain<simulation_most_sources>(next_record(rows), step.sources, 0U, [&](const device uchar* const row, const uint count) {
        const uint slot = row_record<simulation_fluid_feed>(row).slot;
        const auto summed = [&]() {
            const float within = open ? feed_at(row, fine, point, at, matter_followed != 0U).within : 0.0F;
            const int part = metal::simd_sum(int(metal::rint(within * part_steps)));
            metal::simd_is_first() ? void(add_wide(parts[slot - 1U].within, long(part))) : void();
        };
        slot != 0U ? summed() : void();
        return count + 1U;
    });
}

[[kernel]] void simulation_matter_change(metal::texture3d<float, metal::access::write> output [[texture(0)]],
    metal::texture3d<float, metal::access::write> output_color [[texture(1)]],
    metal::texture3d<float, metal::access::write> output_age [[texture(2)]],
    metal::texture3d<float, metal::access::write> output_origin [[texture(3)]],
    metal::texture3d<float, metal::access::write> output_alternate [[texture(4)]],
    metal::texture3d<float, metal::access::write> burning [[texture(5)]],
    const metal::texture3d<float, metal::access::read> matter [[texture(6)]],
    const metal::texture3d<float, metal::access::read> color [[texture(7)]],
    const metal::texture3d<float, metal::access::read> age [[texture(8)]],
    const metal::texture3d<float, metal::access::read> origin [[texture(9)]],
    const metal::texture3d<float, metal::access::read> alternate [[texture(10)]],
    const metal::texture3d<float> faces [[texture(11)]],
    const metal::texture3d<float> skins [[texture(12)]],
    const metal::texture3d<float> earlier [[texture(13)]],
    const metal::texture3d<float> velocity [[texture(14)]],
    const metal::texture3d<float, metal::access::read> air [[texture(15)]],
    const device simulation_fluid_part* const parts [[buffer(0)]],
    constant simulation_fluid_frame& step [[buffer(1)]],
    const device uchar* const rows [[buffer(2)]]) {
    const uint3 index = grid_index();
    const Grid fine = grid_over(step.domain, matter);
    const Gas gas = gas_of(step);
    const float interval = step.interval;
    const int3 cell = int3(index);
    const float3 point = fine.center(cell);
    const float changed_since = metal::is_null_texture(air) ? 0.0F : air.read(uint3(0U)).r - step.air.temperature;
    const Standing standing{fine, gas, matter, {color, age, origin, alternate}, faces, earlier, step.rebased + changed_since};
    const Stained stood = standing(cell);
    const Matter before = stood.matter;
    const simulation_fluid_numbers numbers = numbers_at(step, rows, fine, point, matter_followed != 0U);
    const simulation_matter_rates fading = numbers.fluid.fading;
    const Matter rest = resting(step, point);
    const Matter faded = Matter::of(rest.lanes() + (before.lanes() - rest.lanes()) * metal::exp(-interval * float4(fading.temperature, fading.fuel, fading.smoke, fading.products)));
    const float remaining = metal::exp(-interval * fading.smoke);
    const float4 worn = remaining * stood.stain;
    const Stained left{faded, float4(metal::mix(worn.rgb, float3(faded.smoke), -expm1(-interval * fading.color)), worn.a), remaining * stood.travel};
    const Stained given = fold_feeds(step, rows, fine, point, matter_followed != 0U, left, [&](const Fed& fed, const Stained held) {
        const auto density = [&] { return safe_div(part_steps * fed.within, float(wide_sum(parts[fed.feed.slot - 1U].within)) * fine.spacing.x * fine.spacing.y * fine.spacing.z); };
        return supplied(fed, fed.feed.slot != 0U ? density() : 0.0F, held, gas);
    });
    const float3 skin = pictured(skins, fine, float3(index) + 0.5F, float4(0.0F)).xyz;
    const float touched = -expm1(-skin.z * interval);
    const Matter warmed = with<&Matter::excess>(given.matter, metal::mix(given.matter.excess, safe_div(skin.x, skin.y) - step.air.temperature, touched));
    const simulation_fuel fuel = numbers.fuel;
    const bool waits = fuel.rate > 0.0F && fuel.mixing > 0.0F && warmed.fuel > 0.0F;
    const float delay = waits ? standing.delayed(numbers, Moment::of(step, velocity, velocity, faces).flow, cell, warmed) : 0.0F;
    const Burning fire = fuel.rate > 0.0F ? burned(fuel, gas, warmed, interval, delay) : Burning{warmed, 0.0F, 0.0F};
    const float swelling = float(half(gas.volume(fire.matter) / gas.volume(before) - 1.0F));
    const float thinned = 1.0F / (1.0F + swelling);
    const float smoke = fire.matter.smoke * thinned;
    const float retained = thinned * safe_div(fire.matter.smoke - fire.grown, warmed.smoke);
    const float4 stained = retained * given.stain + float4(float3(thinned * fire.grown), smoke * interval);
    const auto traveled = [&] {
        const Flow flow = Moment::of(step, velocity, velocity, faces).flow;
        const float3 rate = smoke * flow(flow.grid.place(point));
        const auto since = [&](const uint lane) {
            const float elapsed = float2(step.elapsed)[lane];
            return elapsed <= interval ? elapsed * rate : retained * given.travel[lane] + interval * rate;
        };
        return metal::float2x3(since(0U), since(1U));
    };
    const bool open = standing.open(faces, cell);
    const Stained changed = open ? Stained{with<&Matter::smoke>(fire.matter, smoke), stained, metal::is_null_texture(output_origin) ? metal::float2x3(0.0F) : traveled()} : Stained{rest, float4(0.0F)};
    Records{output, output_color, output_age, output_origin, output_alternate}.write(changed, index, 0U, step.turn);
    burning.write(open ? float4(swelling, fire.spent, 0.0F, 0.0F) : float4(0.0F), index);
}

[[kernel]] void simulation_condensation(metal::texture3d<float, metal::access::write> heat [[texture(0)]], constant simulation_fluid_frame& step [[buffer(0)]]) {
    const uint3 index = grid_index();
    const float root = float(index.x) / float(volume_steam_steps);
    heat.write(float4(Steam_mixing::of(step.vapor, step.air.temperature).condensed(root * root).y), index);
}

[[kernel]] void simulation_matter_weigh(metal::texture3d<float, metal::access::write> loads [[texture(0)]],
    const metal::texture3d<float, metal::access::read> matter [[texture(1)]],
    const metal::texture3d<float, metal::access::read> burning [[texture(2)]],
    const metal::texture3d<float> heat [[texture(3)]],
    constant simulation_fluid_frame& step [[buffer(0)]]) {
    const uint3 index = grid_index();
    const Gas gas = gas_of(step);
    const Grid fine = grid_over(step.domain, matter);
    const auto held = [&](const uint3 at) {
        const Matter own = Matter::of(matter.read(at));
        const auto warmed = [&] {
            const float place = Steam_mixing::place(own.smoke, step.vapor.undiluted);
            const float rise = heat.sample(grid_linear, float3((place + 0.5F) / float(volume_steam_steps + 1U), 0.5F, 0.5F)).x;
            return with<&Matter::excess>(own, own.excess + rise);
        };
        return float3(gas.surplus(metal::is_null_texture(heat) ? own : warmed()), burning.read(at).r, gas.surplus(resting(step, fine.center(int3(at)))));
    };
    loads.write(float4(block_mean<simulation_most_refinement>(Blocks::between(matter, loads), index, held), 0.0F), index);
}

// --- [TRANSPORT]

[[kernel]] void simulation_matter_drain(metal::texture3d<float, metal::access::write> drained [[texture(0)]],
    const metal::texture3d<float> velocity [[texture(1)]],
    const metal::texture3d<float> faces [[texture(2)]],
    const metal::texture3d<float, metal::access::read> provisional [[texture(3)]],
    const metal::texture3d<float, metal::access::read> pressure [[texture(4)]],
    const metal::texture3d<float, metal::access::read> loads [[texture(5)]],
    constant simulation_fluid_frame& step [[buffer(0)]]) {
    const uint3 index = grid_index();
    const Transport transport = Transport::of(step, grid_over(step.domain, drained), velocity, faces, provisional, pressure, loads);
    drained.write(float4(transport.lost(int3(index))), index);
}

[[kernel]] void simulation_matter_carry(metal::texture3d<float, metal::access::write> output [[texture(0)]],
    metal::texture3d<float, metal::access::write> output_color [[texture(1)]],
    metal::texture3d<float, metal::access::write> output_age [[texture(2)]],
    metal::texture3d<float, metal::access::write> output_origin [[texture(3)]],
    metal::texture3d<float, metal::access::write> output_alternate [[texture(4)]],
    const metal::texture3d<float, metal::access::read> matter [[texture(5)]],
    const metal::texture3d<float, metal::access::read> color [[texture(6)]],
    const metal::texture3d<float, metal::access::read> age [[texture(7)]],
    const metal::texture3d<float, metal::access::read> origin [[texture(8)]],
    const metal::texture3d<float, metal::access::read> alternate [[texture(9)]],
    const metal::texture3d<float> velocity [[texture(10)]],
    const metal::texture3d<float> faces [[texture(11)]],
    const metal::texture3d<float, metal::access::read> drained [[texture(12)]],
    const metal::texture3d<float, metal::access::read> provisional [[texture(13)]],
    const metal::texture3d<float, metal::access::read> pressure [[texture(14)]],
    const metal::texture3d<float, metal::access::read> loads [[texture(15)]],
    const metal::texture3d<float, metal::access::read> burning [[texture(16)]],
    constant simulation_fluid_frame& step [[buffer(0)]]) {
    const uint3 index = grid_index();
    const int3 cell = int3(index);
    const Gas gas = gas_of(step);
    const Grid fine = grid_over(step.domain, matter);
    const Transport transport = Transport::of(step, fine, velocity, faces, provisional, pressure, loads);
    const Stains stains{color, age, origin, alternate};
    const auto loaded = [&](const uint3 at) { return Load::of(gas, Matter::of(matter.read(at)), stains.read(at), stains.travel(at)); };
    const auto filled = [&](const uint3 at, const uint done) { return metal::fma(burning.read(at).r, 1.0F - float(done) / float(step.parts), 1.0F); };
    const auto sent = [&](const int3 donor, const uint axis, const float advection, const float spread, const float direction) {
        const auto outgoing = [&] {
            const Load held = loaded(uint3(donor));
            const float share = drained.read(uint3(donor)).r / filled(uint3(donor), step.part);
            const auto sharpened = [&] {
                const auto beside = [&](const int3 offset) { return fine.beside(donor, offset, held, [&](const int3 near) { return transport.opened(near) ? loaded(uint3(near)) : held; }); };
                return held.bent(beside(-axis_unit(axis)), beside(axis_unit(axis)), direction * 0.5F * step.numbers.fluid.sharpness * (1.0F - share));
            };
            const bool sharp = advection > 0.0F && step.numbers.fluid.sharpness > 0.0F && share < 1.0F;
            return (sharp ? sharpened() : held).scaled(advection).joined(held.scaled(spread)).scaled(1.0F / metal::max(1.0F, share));
        };
        const auto entering = [&] { return Load::of(gas, resting(step, fine.center(donor)), float4(0.0F)).scaled(advection + spread); };
        return !(advection + spread > 0.0F) ? Load{float4(0.0F), float4(0.0F), 0.0F} : fine.holds(donor) ? outgoing() : entering();
    };
    const auto passed = [&](const int3 at, const uint axis) {
        const Exchange met = transport.boundary(at, axis);
        return sent(met.lower, axis, metal::max(met.carried, 0.0F), met.spread, 1.0F).joined(sent(met.upper, axis, metal::max(-met.carried, 0.0F), met.spread, -1.0F).scaled(-1.0F));
    };
    const Matter own = Matter::of(matter.read(index));
    const Load load = fold(Steps<3U>(), Load::of(gas, own, stains.read(index), stains.travel(index)).scaled(filled(index, step.part)), [&](const uint axis, const Load held) {
        return held.joined(passed(cell, axis)).joined(passed(cell + axis_unit(axis), axis).scaled(-1.0F));
    });
    const Stained arrived = transport.opened(cell) ? load.unpacked(own, filled(index, step.part + 1U)) : Stained{resting(step, fine.center(cell)), float4(0.0F)};
    Records{output, output_color, output_age, output_origin, output_alternate}.write(arrived, index, 1U, step.turn * step.parts + step.part);
}

// --- [DIFFUSION]

[[kernel]] void simulation_diffusion(metal::texture3d<float, metal::access::write> amounts [[texture(0)]],
    metal::texture3d<float, metal::access::write> source [[texture(1)]],
    metal::texture3d<float, metal::access::write> stains [[texture(2)]],
    metal::texture3d<float, metal::access::write> stain_source [[texture(3)]],
    metal::texture3d<float, metal::access::write> origin [[texture(4)]],
    metal::texture3d<float, metal::access::write> origin_source [[texture(5)]],
    metal::texture3d<float, metal::access::write> alternate [[texture(6)]],
    metal::texture3d<float, metal::access::write> alternate_source [[texture(7)]],
    metal::texture3d<float, metal::access::write> weights [[texture(8)]],
    metal::texture3d<float, metal::access::write> drains [[texture(9)]],
    const metal::texture3d<float, metal::access::read> matter [[texture(10)]],
    const metal::texture3d<float, metal::access::read> color [[texture(11)]],
    const metal::texture3d<float, metal::access::read> age [[texture(12)]],
    const metal::texture3d<float, metal::access::read> held_origin [[texture(13)]],
    const metal::texture3d<float, metal::access::read> held_alternate [[texture(14)]],
    const metal::texture3d<float> faces [[texture(15)]],
    constant simulation_fluid_frame& step [[buffer(0)]]) {
    const uint3 index = grid_index();
    const int3 cell = int3(index);
    const Grid fine = grid_over(step.domain, matter);
    const Gas gas = gas_of(step);
    const Grid coarse = metal::is_null_texture(faces) ? fine : grid_over(step.domain, faces);
    const Flow flow{coarse, metal::texture3d<float>(), faces, &step.outside};
    const auto open = [&](const int3 at) { return pictured(faces, fine, float3(at) + 0.5F, float4(1.0F)).w > 0.0F; };
    const Matter held = Matter::of(matter.read(index));
    const float volume = gas.volume(held);
    const float mass = 1.0F / volume;
    const bool free = open(cell);
    const auto passing = [&](const uint axis) {
        const float3 place = float3(cell) + 0.5F - 0.5F * float3(axis_unit(axis));
        const float across = fine.beside(cell, -axis_unit(axis), mass, [&](const int3 before) {
            const float neighbor = 1.0F / gas.volume(Matter::of(matter.read(uint3(before))));
            return open(before) ? 0.5F * (mass + neighbor) : 0.0F;
        });
        return across * Transport::aperture(fine, flow, place, axis);
    };
    const float4 conductance = free ? float4(along_axes(passing), mass) : float4(0.0F);
    const float drain = mass / (step.interval * step.numbers.fluid.diffusivity);
    const float4 shares = held.lanes() * float4(1.0F, 1.0F, volume, 1.0F);
    const float3 below = metal::select(float3(0.0F), conductance.xyz, fine.open_below && cell == 0);
    const float3 above = metal::select(float3(0.0F), float3(conductance.w), fine.open_above && cell == fine.cells - 1);
    const float incoming = 2.0F * metal::dot(below + above, fine.steepness()) * resting(step, fine.center(cell)).excess;
    amounts.write(shares, index);
    source.write(-drain * shares - float4(incoming, 0.0F, 0.0F, 0.0F), index);
    weights.write(conductance, index);
    drains.write(float4(drain), index);
    const auto prepared = [&](const auto solution, const auto target, const float4 carried) {
        const float4 initial = volume * carried;
        solution.write(initial, index);
        target.write(-drain * initial, index);
    };
    metal::is_null_texture(stains) ? void() : prepared(stains, stain_source, Stains{color, age, held_origin, held_alternate}.read(index));
    metal::is_null_texture(origin) ? void() : prepared(origin, origin_source, held_origin.read(index));
    metal::is_null_texture(alternate) ? void() : prepared(alternate, alternate_source, held_alternate.read(index));
}

[[kernel]] void simulation_diffused(metal::texture3d<float, metal::access::write> output [[texture(0)]],
    metal::texture3d<float, metal::access::write> output_color [[texture(1)]],
    metal::texture3d<float, metal::access::write> output_age [[texture(2)]],
    metal::texture3d<float, metal::access::write> output_origin [[texture(3)]],
    metal::texture3d<float, metal::access::write> output_alternate [[texture(4)]],
    const metal::texture3d<float, metal::access::read> amounts [[texture(5)]],
    const metal::texture3d<float, metal::access::read> stains [[texture(6)]],
    const metal::texture3d<float, metal::access::read> origin [[texture(7)]],
    const metal::texture3d<float, metal::access::read> alternate [[texture(8)]],
    const metal::texture3d<float, metal::access::read> drains [[texture(9)]],
    constant simulation_fluid_frame& step [[buffer(0)]]) {
    const uint3 index = grid_index();
    const float mass = drains.read(index).r * (step.interval * step.numbers.fluid.diffusivity);
    const Matter held = Matter::of(amounts.read(index) * float4(1.0F, 1.0F, mass, 1.0F)).bounded();
    const float4 stained = metal::is_null_texture(stains) ? float4(0.0F) : metal::max(mass * stains.read(index), 0.0F);
    const auto travel = metal::is_null_texture(origin) ? metal::float2x3(0.0F) : mass * metal::float2x3(origin.read(index).xyz, alternate.read(index).xyz);
    Records{output, output_color, output_age, output_origin, output_alternate}.write({held, stained, travel}, index, 2U, step.turn);
}
