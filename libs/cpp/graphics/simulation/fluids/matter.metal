#include "combustion.h"
#include "flow.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/simulation/domain.h"
#include "matter.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Stained {
    Matter matter;
    float4 stain;
};

struct Stains {
    Grid_cells color;
    Grid_cells age;

    auto read(const uint3 at, const float white = 0.0F) const -> float4 {
        return float4(metal::is_null_texture(color) ? float3(white) : color.read(at).rgb, metal::is_null_texture(age) ? 0.0F : age.read(at).r);
    }
};

struct Records {
    Grid_output matter;
    Grid_output color;
    Grid_output age;

    auto write(const Stained held, const uint3 at, const uint key) const -> void {
        const float4 lanes = dithered(held.matter.lanes(), uint4(at, key));
        const float4 stain = dithered(held.stain, uint4(at.yzx, key));
        matter.write(lanes, at);
        metal::is_null_texture(color) ? void() : color.write(float4(stain.rgb, lanes.z), at);
        metal::is_null_texture(age) ? void() : age.write(float4(stain.a, lanes.z, 0.0F, 0.0F), at);
    }
};

struct Load {
    float4 amounts;
    float4 stain;
    float mass;

    static auto of(const Gas gas, const Matter matter, const float4 stain) -> Load {
        const float mass = 1.0F / gas.volume(matter);
        return {matter.lanes() * float4(mass, mass, 1.0F, mass), stain, mass};
    }

    auto scaled(const float share) const -> Load { return {share * amounts, share * stain, share * mass}; }

    auto joined(const Load other) const -> Load { return {amounts + other.amounts, stain + other.stain, mass + other.mass}; }

    auto bent(const Load below, const Load above, const float reach) const -> Load {
        const auto turned = [&](const auto before, const auto own, const auto after) {
            const auto fall = own - before;
            const auto rise = after - own;
            return own + reach * metal::select(decltype(fall * rise)(0.0F), metal::copysign(metal::min(metal::abs(fall), metal::abs(rise)), fall), fall * rise > 0.0F);
        };
        return {turned(below.amounts, amounts, above.amounts), turned(below.stain, stain, above.stain), turned(below.mass, mass, above.mass)};
    }

    auto unpacked(const Matter own) const -> Stained { return {Matter::of(safe_div(amounts, float4(mass, mass, 1.0F, mass), own.lanes())).bounded(), metal::max(stain, 0.0F)}; }
};

struct Boundary {
    int3 lower;
    int3 upper;
    float carried;
    float spread;
};

struct Transport {
    Grid fine;
    Flow flow;
    Heaviness heaviness;
    Grid_cells provisional;
    Grid_cells pressure;
    float interval;
    float diffusion;

    [[gnu::always_inline]] static auto of(
        constant simulation_fluid_step& step, const Grid fine, const Grid_field velocity, const Grid_field faces, const Grid_cells provisional, const Grid_cells pressure, const Grid_cells loads)
        -> Transport {
        const Moment moment = Moment::of(step, velocity, velocity, faces);
        return {fine, moment.flow, moment.heaviness(loads), provisional, pressure, step.interval, step.interval * fine.diffusing(step.fluid.diffusivity, step.interval)};
    }

    auto position(const float3 place) const -> float3 { return place * float3(flow.grid.cells) / float3(fine.cells); }

    auto opened(const int3 cell) const -> bool { return flow.open(position(float3(cell) + 0.5F)) > 0.0F; }

    auto boundary(const int3 cell, const uint axis) const -> Boundary {
        const int3 upper = fine.around(cell);
        const int3 lower = fine.around(cell - axis_unit(axis));
        const bool below = fine.holds(lower);
        const bool above = fine.holds(upper);
        const bool joined = fine.cells[axis] > 1 && (below ? opened(lower) : fine.open_below[axis]) && (above ? opened(upper) : fine.open_above[axis]);
        const auto exchange = [&] {
            const float3 shift = 0.5F * float3(axis_unit(axis));
            const float3 place = position(float3(upper) + 0.5F - shift);
            const float share = !above || metal::is_null_texture(flow.faces) ? 1.0F : metal::saturate(flow.faces.sample(grid_linear, flow.grid.coordinate(place + shift))[axis]);
            const auto outlet = [&] {
                const int3 at = metal::min(metal::max(int3(metal::floor(place - shift)), int3(0)), flow.grid.cells - 1);
                return provisional.read(uint3(at))[axis] + heaviness.yielding(heaviness.surplus(at)) * 2.0F * pressure.read(uint3(at)).r / flow.grid.spacing[axis];
            };
            const float carried = share * interval * (above ? flow.component(place, axis) : outlet()) / fine.spacing[axis];
            return Boundary{lower, upper, carried, share * diffusion / (fine.spacing[axis] * fine.spacing[axis])};
        };
        return joined ? exchange() : Boundary{lower, upper, 0.0F, 0.0F};
    }

    auto lost(const int3 cell) const -> float {
        const auto outward = [&](const Boundary met, const float direction) { return metal::max(direction * met.carried, 0.0F) + met.spread; };
        const auto along = [&](const uint axis) { return outward(boundary(cell, axis), -1.0F) + outward(boundary(cell + axis_unit(axis), axis), 1.0F); };
        return metal::dot(along_axes(along), 1.0F);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto fed(const simulation_fluid_source source, const Stained held, const simulation_air air, const float3 point, const float share, const float active) -> Stained {
    const bool toward = source.supply == simulation_supply_toward;
    const simulation_matter given = source.matter;
    const simulation_matter_rates rates = source.rates;
    const float3 color = float3(given.color) * tinted(source.shape, point);
    const float4 speed(rates.temperature, rates.fuel, rates.smoke, rates.products);
    const float4 values(given.temperature - (toward ? air.temperature : 0.0F), given.fuel, given.smoke, given.products);
    const float4 portion = share * (toward ? -expm1(-speed * active) : speed * active);
    const Matter matter = Matter::of((toward ? 1.0F - portion : float4(1.0F)) * held.matter.lanes() + portion * values).bounded();
    const float4 stain = (toward ? 1.0F - portion.z : 1.0F) * held.stain + float4(portion.z * values.z * color, 0.0F);
    const float dyed = share * -expm1(-rates.color * active);
    return {matter, float4(metal::mix(stain.rgb, matter.smoke * color, dyed), stain.a)};
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [CHANGE]

[[kernel]] void simulation_matter_change(Grid_output output [[texture(0)]],
    Grid_output output_color [[texture(1)]],
    Grid_output output_age [[texture(2)]],
    Grid_output burning [[texture(3)]],
    const Grid_cells matter [[texture(4)]],
    const Grid_cells color [[texture(5)]],
    const Grid_cells age [[texture(6)]],
    const Grid_field faces [[texture(7)]],
    const Grid_field skins [[texture(8)]],
    constant simulation_fluid_step& step [[buffer(0)]],
    const device simulation_fluid_source* sources [[buffer(1)]]) {
    const uint3 index = grid_index();
    const Grid fine = Grid::of(step.domain, matter);
    const Gas gas{step.air};
    const float interval = step.interval;
    const float3 point = fine.center(int3(index));
    const float3 across = fine.coordinate(float3(index) + 0.5F);
    const Matter before = Matter::of(matter.read(index));
    const simulation_matter_rates fading = step.fluid.fading;
    const Matter faded = Matter::of(before.lanes() * metal::exp(-interval * float4(fading.temperature, fading.fuel, fading.smoke, fading.products)));
    const float4 worn = metal::exp(-interval * fading.smoke) * Stains{color, age}.read(index, before.smoke);
    const Stained given = fold(Steps<simulation_most_sources>(step.sources),
        Stained{faded, float4(metal::mix(worn.rgb, float3(faded.smoke), -expm1(-interval * fading.color)), worn.a)},
        [&](const uint at, const Stained held) {
            const simulation_fluid_source source = sources[at];
            const float active = active_time(source, step.time, interval);
            const float share = supplied(source, point, fine.narrowest(), step.time, active);
            return share > 0.0F ? fed(source, held, step.air, point, share, active) : held;
        });
    const float3 skin = metal::is_null_texture(skins) ? float3(0.0F) : skins.sample(grid_linear, across).xyz;
    const float touched = -expm1(-skin.z * interval);
    const Matter warmed = with<&Matter::excess>(given.matter, metal::mix(given.matter.excess, safe_div(skin.x, skin.y), touched));
    const Burning fire = step.fuel.rate > 0.0F ? burned(step.fuel, gas, warmed, interval) : Burning{warmed, 0.0F, 0.0F};
    const float swelling = float(half(gas.volume(fire.matter) / gas.volume(before) - 1.0F));
    const float thinned = 1.0F / (1.0F + swelling);
    const float smoke = fire.matter.smoke * thinned;
    const float4 stained = thinned * (safe_div(fire.matter.smoke - fire.grown, warmed.smoke) * given.stain + float4(float3(fire.grown), 0.0F));
    const bool open = metal::is_null_texture(faces) || faces.sample(grid_linear, across).w > 0.0F;
    const Stained changed = open ? Stained{with<&Matter::smoke>(fire.matter, smoke), stained + float4(float3(0.0F), smoke * interval)} : Stained{Matter{}, float4(0.0F)};
    Records{output, output_color, output_age}.write(changed, index, as_type<uint>(step.time));
    burning.write(open ? float4(swelling, fire.spent, 0.0F, 0.0F) : float4(0.0F), index);
}

[[kernel]] void simulation_matter_weigh(
    Grid_output loads [[texture(0)]], const Grid_cells matter [[texture(1)]], const Grid_cells burning [[texture(2)]], constant simulation_fluid_step& step [[buffer(0)]]) {
    const uint3 index = grid_index();
    const Gas gas{step.air};
    const auto held = [&](const uint3 at) { return float2(gas.surplus(Matter::of(matter.read(at))), burning.read(at).r); };
    loads.write(float4(block_mean<simulation_most_refinement>(Blocks::between(matter, loads), index, held), 0.0F, 0.0F), index);
}

// --- [TRANSPORT]

[[kernel]] void simulation_matter_drain(Grid_output drained [[texture(0)]],
    const Grid_field velocity [[texture(1)]],
    const Grid_field faces [[texture(2)]],
    const Grid_cells provisional [[texture(3)]],
    const Grid_cells pressure [[texture(4)]],
    const Grid_cells loads [[texture(5)]],
    const Grid_cells burning [[texture(6)]],
    constant simulation_fluid_step& step [[buffer(0)]]) {
    const uint3 index = grid_index();
    const Transport transport = Transport::of(step, Grid::of(step.domain, drained), velocity, faces, provisional, pressure, loads);
    drained.write(float4(transport.lost(int3(index)) / (1.0F + burning.read(index).r)), index);
}

[[kernel]] void simulation_matter_carry(Grid_output output [[texture(0)]],
    Grid_output output_color [[texture(1)]],
    Grid_output output_age [[texture(2)]],
    const Grid_cells matter [[texture(3)]],
    const Grid_cells color [[texture(4)]],
    const Grid_cells age [[texture(5)]],
    const Grid_field velocity [[texture(6)]],
    const Grid_field faces [[texture(7)]],
    const Grid_cells drained [[texture(8)]],
    const Grid_cells provisional [[texture(9)]],
    const Grid_cells pressure [[texture(10)]],
    const Grid_cells loads [[texture(11)]],
    const Grid_cells burning [[texture(12)]],
    constant simulation_fluid_step& step [[buffer(0)]]) {
    const uint3 index = grid_index();
    const int3 cell = int3(index);
    const Gas gas{step.air};
    const Grid fine = Grid::of(step.domain, matter);
    const Transport transport = Transport::of(step, fine, velocity, faces, provisional, pressure, loads);
    const Stains stains{color, age};
    const auto loaded = [&](const uint3 at) { return Load::of(gas, Matter::of(matter.read(at)), stains.read(at)); };
    const auto sent = [&](const int3 donor, const uint axis, const float advection, const float spread, const float direction) {
        const auto outgoing = [&] {
            const Load held = loaded(uint3(donor));
            const float share = drained.read(uint3(donor)).r;
            const auto sharpened = [&] {
                const auto beside = [&](const int3 offset) {
                    const int3 near = fine.around(donor + offset);
                    return fine.holds(near) && transport.opened(near) ? loaded(uint3(near)) : held;
                };
                return held.bent(beside(-axis_unit(axis)), beside(axis_unit(axis)), direction * 0.5F * step.fluid.sharpness * (1.0F - share));
            };
            const bool sharp = advection > 0.0F && step.fluid.sharpness > 0.0F && share < 1.0F;
            return (sharp ? sharpened() : held).scaled(advection).joined(held.scaled(spread)).scaled(1.0F / metal::max(1.0F, share));
        };
        return advection + spread > 0.0F && fine.holds(donor) ? outgoing() : Load{float4(0.0F), float4(0.0F), advection + spread};
    };
    const auto passed = [&](const int3 at, const uint axis) {
        const Boundary met = transport.boundary(at, axis);
        return sent(met.lower, axis, metal::max(met.carried, 0.0F), met.spread, 1.0F).joined(sent(met.upper, axis, metal::max(-met.carried, 0.0F), met.spread, -1.0F).scaled(-1.0F));
    };
    const Matter own = Matter::of(matter.read(index));
    const Load load = fold(Steps<3U>(), Load::of(gas, own, stains.read(index)).scaled(1.0F + burning.read(index).r), [&](const uint axis, const Load held) {
        return held.joined(passed(cell, axis)).joined(passed(cell + axis_unit(axis), axis).scaled(-1.0F));
    });
    const Stained arrived = transport.opened(cell) ? load.unpacked(own) : Stained{Matter{}, float4(0.0F)};
    Records{output, output_color, output_age}.write(arrived, index, ~as_type<uint>(step.time));
}
