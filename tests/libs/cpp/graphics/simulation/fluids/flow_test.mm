#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <numbers>
#include <numeric>
#include <ranges>
#include <vector>

#include "../library.hpp"

namespace {

using Catch::Matchers::RangeEquals;
using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;
using test::simulation::ball;
using test::simulation::Fluid;
using test::simulation::given;
using test::simulation::Library;
using test::simulation::plume;
using test::simulation::Setting;
using test::simulation::weighty;

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto frame = 1.0F / 60.0F;
constexpr auto forever = 100.0F;
constexpr auto at_once = 1e6F;
constexpr simulation_fuel gas{.heat = 5e7F, .heat_capacity = 1200.0F, .oxygen = 4.0F, .ignition = 700.0F, .activation = 9000.0F, .rate = 200.0F};

auto summed(const auto& values) -> double { return std::ranges::fold_left(values, 0.0, std::plus{}); }

auto fastest(const std::vector<std::array<float, 4>>& velocity) -> float {
    return std::ranges::max(velocity | std::views::transform([](const auto& held) static { return std::hypot(held[0], held[1], held[2]); }));
}

auto away(const Setting& setting, std::size_t cell, packed_float3 point) -> float {
    const auto width = setting.resolution.cell;
    const auto side = static_cast<std::size_t>(std::lround(setting.domain.size.x / width));
    const auto along = [&](std::size_t step, float to) { return (static_cast<float>(cell / step % side) + 0.5F) * width - to; };
    return std::hypot(along(1U, point.x), along(side, point.y), along(side * side, point.z));
}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [FLOW]

TEST_CASE_METHOD(Library, "a projected flow carries as much into every free cell as out of it", "[native][gpu][simulation]") {
    constexpr std::array steps{1UZ, 32UZ, 1024UZ};
    const auto [solver, blocked] = GENERATE(table<simulation_solver, bool>({{simulation_solver_transform, false}, {simulation_solver_multigrid, false}, {simulation_solver_automatic, true}}));
    const auto setting = plume(solver, blocked);
    const auto velocity = Fluid{*this, setting}.at(0.4, simulation_quantity_velocity);
    const auto gained = [&](std::size_t cell) {
        const bool inner = std::ranges::all_of(steps, [&](std::size_t step) { return cell / step % 32U > 0U && cell / step % 32U < 31U; });
        const bool free =
            std::ranges::all_of(setting.bodies, [&](const simulation_body& body) { return away(setting, cell, body.shape.center) >= body.shape.radius + 2.0F * setting.resolution.cell; });
        const auto through = [&](std::size_t axis) { return velocity[cell + steps[axis]][axis] - velocity[cell][axis]; };
        return inner && free ? std::abs(through(0U) + through(1U) + through(2U)) : 0.0F;
    };
    REQUIRE(fastest(velocity) > 0.2F);
    CHECK(std::ranges::max(std::views::indices(velocity.size()) | std::views::transform(gained)) < 0.02F * fastest(velocity));
}

TEST_CASE_METHOD(Library, "a warm ball let go rises as its weight moves it and the air around it", "[native][gpu][simulation]") {
    constexpr auto warm = 600.0F;
    constexpr auto instant = 1e-2F;
    constexpr packed_float3 middle{.x = 0.2F, .y = 0.2F, .z = 0.2F};
    auto setting = Setting::cube(40U, 0.01F, simulation_side_closed);
    setting.clock.frame = double{instant};
    setting.sources = {given(ball(middle, 0.05F), {.temperature = warm}, at_once, {0.0F, instant})};
    const Fluid fluid{*this, setting};
    fluid.world.reach(double{instant});
    setting.sources.clear();
    setting.scene.fluid = weighty;
    fluid.edit(setting);
    const auto velocity = fluid.at(2.0 * double{instant}, simulation_quantity_velocity);
    const auto rising = std::views::indices(velocity.size())
                        | std::views::filter([&](std::size_t cell) { return away(setting, cell, middle) < 0.035F; })
                        | std::views::transform([&](std::size_t cell) { return velocity[cell][1]; })
                        | std::ranges::to<std::vector>();
    const auto lightness = setting.scene.air.temperature / warm;
    CHECK_THAT(summed(rising) / static_cast<double>(rising.size()) / double{instant}, WithinRel(double{9.81F * (1.0F - lightness) / (lightness + 0.5F)}, 0.1));
}

TEST_CASE_METHOD(Library, "smoke travels as fast as the air at any number of cells a step", "[native][gpu][simulation]") {
    constexpr auto speed = 1.0F;
    auto setting = Setting::cube(32U, 0.01F, simulation_side_periodic);
    setting.resolution.courant = GENERATE(1.0F, 3.0F);
    setting.resolution.refinement = GENERATE(1U, 2U);
    setting.sources = {
        {.shape = setting.whole(), .velocity = {.x = speed, .y = 0.0F, .z = 0.0F}, .push = at_once, .active = {0.0F, forever}},
        given(ball({.x = 0.08F, .y = 0.16F, .z = 0.16F}, 0.04F), {.smoke = 1e-3F}, at_once, {frame, 2.0F * frame})
    };
    const Fluid fluid{*this, setting};
    const auto middle_at = [&](int frames) {
        fluid.world.reach(frames / 60.0);
        const auto smoke = fluid.values(simulation_quantity_smoke);
        const auto row = 32UZ * setting.resolution.refinement;
        const auto places =
            std::views::indices(smoke.size()) | std::views::transform([&](std::size_t cell) { return double{smoke[cell]} * (static_cast<double>(cell % row) + 0.5) / static_cast<double>(row); });
        return summed(places) / summed(smoke) * double{setting.domain.size.x};
    };
    const auto start = middle_at(2);
    CHECK_THAT(middle_at(8) - start, WithinRel(0.1 * double{speed}, 0.05));
}

TEST_CASE_METHOD(Library, "gas at rest stays at rest while a closed box warms it evenly", "[native][gpu][simulation]") {
    auto setting = Setting::cube(16U, 0.02F, simulation_side_closed);
    setting.resolution.solver = simulation_solver_multigrid;
    setting.scene.fluid = weighty;
    setting.sources = {given(setting.whole(), {.temperature = 170.0F}, 1.0F, {0.0F, forever}, simulation_supply_added)};
    const Fluid fluid{*this, setting};
    CHECK(fastest(fluid.at(10.0, simulation_quantity_velocity)) < 0.005F);
    const auto temperature = fluid.values(simulation_quantity_temperature);
    CHECK_THAT(summed(temperature) / static_cast<double>(temperature.size()), WithinRel(1993.0, 0.005));
}

// --- [MATTER]

TEST_CASE_METHOD(Library, "gas heated evenly in the open keeps its heat and thins its smoke by what it grew", "[native][gpu][simulation]") {
    constexpr auto smoke = 1e-3F;
    constexpr auto hot = 1800.0F;
    auto setting = Setting::cube(16U, 0.02F, simulation_side_open);
    const auto cold = setting.scene.air.temperature;
    setting.sources = {given(setting.whole(), {.smoke = smoke}, at_once, {0.0F, 0.1F * frame}), given(setting.whole(), {.temperature = hot - cold}, 1.0F, {0.0F, 1.0F}, simulation_supply_added)};
    const Fluid fluid{*this, setting};
    fluid.world.reach(1.0);
    constexpr auto middle = 8UZ * (1UZ + 16UZ * (1UZ + 16UZ));
    CHECK_THAT(fluid.values(simulation_quantity_temperature)[middle], WithinRel(hot, 0.01F));
    CHECK_THAT(fluid.values(simulation_quantity_smoke)[middle], WithinRel(smoke * cold / hot, 0.03F));
}

TEST_CASE_METHOD(Library, "smoke in a closed box is lost neither to a heater nor to a body that moves through it", "[native][gpu][simulation]") {
    constexpr auto speed = 0.3F;
    const auto placed = [](int at) static {
        return simulation_body{.shape = ball({.x = 0.14F + speed * frame * static_cast<float>(at), .y = 0.3F, .z = 0.24F}, 0.07F), .velocity = {.x = speed, .y = 0.0F, .z = 0.0F}};
    };
    auto setting = Setting::cube(24U, 0.02F, simulation_side_closed);
    setting.scene.fluid = weighty;
    setting.sources = {given(setting.whole(), {.smoke = 1e-3F}, at_once, {0.0F, frame}), given(ball({.x = 0.24F, .y = 0.08F, .z = 0.24F}, 0.05F), {.temperature = 900.0F}, 60.0F, {frame, forever})};
    setting.bodies = {placed(0)};
    const Fluid fluid{*this, setting};
    fluid.world.reach(double{frame});
    const auto before = summed(fluid.values(simulation_quantity_smoke));
    std::ranges::for_each(std::views::iota(1, 40), [&](int at) {
        setting.bodies = {placed(at)};
        fluid.edit(setting);
        fluid.world.reach((at + 1) / 60.0);
    });
    REQUIRE(std::ranges::max(fluid.values(simulation_quantity_temperature)) > 800.0F);
    CHECK_THAT(summed(fluid.values(simulation_quantity_smoke)), WithinRel(before, 0.02));
}

TEST_CASE_METHOD(Library, "a source smaller than a cell gives its whole amount wherever it stands", "[native][gpu][simulation]") {
    constexpr auto density = 50.0F;
    constexpr auto rate = 10.0F;
    const auto radius = GENERATE(0.004F, 0.015F, 0.035F);
    const auto place = 0.16F + GENERATE(0.0F, 0.005F, 0.01F);
    auto setting = Setting::cube(16U, 0.02F, simulation_side_closed);
    setting.sources = {given(ball({.x = place, .y = place, .z = place}, radius), {.smoke = density}, rate, {0.0F, 0.1F}, simulation_supply_added)};
    const Fluid fluid{*this, setting};
    fluid.world.reach(0.1);
    const auto content = 4.0 / 3.0 * std::numbers::pi * std::pow(double{radius}, 3.0);
    CHECK_THAT(summed(fluid.values(simulation_quantity_smoke)) * std::pow(0.02, 3.0), WithinRel(content * double{density * rate * 0.1F}, 0.06));
}

TEST_CASE_METHOD(Library, "what a wall or a picture leaves of a shape gives the whole of its total", "[native][gpu][simulation]") {
    constexpr auto rate = 1e-4F;
    const auto [walled, cut] = GENERATE(table<bool, bool>({{false, false}, {true, false}, {false, true}}));
    const auto quarter = filled(2U, 2U, [](NSUInteger column, NSUInteger row) static { return column + row == 0U ? std::array{1.0F, 1.0F, 1.0F, 1.0F} : std::array<float, 4>{}; });
    const field_picture drawn{
        .picture = {.texture = (__bridge void*)quarter, .content = field_picture_content_data, .form = field_picture_form_single, .slot = 0U}, .sampling = field_sampling_nearest
    };
    const field_node field{.type = field_kind_picture, .record = &drawn};
    auto setting = Setting::cube(16U, 0.02F, simulation_side_closed);
    setting.sources = {given(ball({.x = 0.16F, .y = 0.16F, .z = 0.16F}, 0.05F), {.smoke = 1.0F}, rate, {0.0F, 0.1F}, simulation_supply_total)};
    setting.sources.front().shape.field = cut ? 1U : 0U;
    setting.sources.front().shape.lane = field_lane_w;
    setting.scene.follows = {.fields = &field, .field_count = 1U};
    const simulation_body wall{.shape = {.center = {.x = 0.08F, .y = 0.16F, .z = 0.16F}, .extent = {.x = 0.08F, .y = 0.16F, .z = 0.16F}}};
    setting.bodies.assign(walled ? 1U : 0U, wall);
    const Fluid fluid{*this, setting};
    fluid.world.reach(0.1);
    CHECK_THAT(summed(fluid.values(simulation_quantity_smoke)) * std::pow(0.02, 3.0), WithinRel(double{rate} * 0.1, 0.02));
}

// --- [WALLS]

TEST_CASE_METHOD(Library, "a wall thinner than a cell keeps what is on one side of it there", "[native][gpu][simulation]") {
    const auto shift = GENERATE(0.0F, 0.005F, 0.01F);
    auto setting = Setting::cube(16U, 0.02F, simulation_side_closed);
    setting.bodies = {{.shape = {.center = {.x = 0.16F + shift, .y = 0.16F, .z = 0.16F}, .extent = {.x = 0.002F, .y = 0.32F, .z = 0.32F}}}};
    setting.sources = {
        given({.center = {.x = 0.04F, .y = 0.16F, .z = 0.16F}, .extent = {.x = 0.04F, .y = 0.32F, .z = 0.32F}}, {.smoke = 1e-3F}, at_once, {0.0F, frame}),
        {.shape = ball({.x = 0.08F, .y = 0.08F, .z = 0.16F}, 0.05F), .velocity = {.x = 1.0F, .y = 0.0F, .z = 0.0F}, .push = 50.0F, .active = {0.0F, forever}}
    };
    const Fluid fluid{*this, setting};
    fluid.world.reach(1.0);
    const auto smoke = fluid.values(simulation_quantity_smoke);
    const auto beyond = std::views::indices(smoke.size()) | std::views::transform([&](std::size_t cell) { return cell % 16U >= 10U ? smoke[cell] : 0.0F; });
    REQUIRE(summed(smoke) > 0.0);
    CHECK(summed(beyond) < 1e-6 * summed(smoke));
}

TEST_CASE_METHOD(Library, "a warm wall warms what stands beside it and nothing at the far side of a closed box", "[native][gpu][simulation]") {
    constexpr auto across = 32UZ;
    Setting setting{.domain = {.size = {.x = 0.32F, .y = 0.16F, .z = 0.02F}}};
    setting.resolution.refinement = 2U;
    setting.bodies = {{.shape = {.center = {.x = 0.02F, .y = 0.08F, .z = 0.01F}, .extent = {.x = 0.02F, .y = 0.08F, .z = 0.01F}}, .temperature = 900.0F, .warming = 20.0F}};
    const Fluid fluid{*this, setting};
    fluid.world.reach(0.1);
    const auto temperature = fluid.values(simulation_quantity_temperature);
    REQUIRE(temperature.size() == across * 16U);
    const auto column = [&](std::size_t place) {
        return std::views::indices(16UZ) | std::views::transform([&, place](std::size_t row) { return temperature[place + across * row] - setting.scene.air.temperature; });
    };
    CHECK(std::ranges::min(column(4U)) > 50.0F);
    CHECK_THAT(std::ranges::max(column(across - 1U)), WithinAbs(0.0, 1.0));
}

// --- [FIRE]

TEST_CASE_METHOD(Library, "a sealed box of mixed fuel burns to the heat it holds", "[native][gpu][simulation]") {
    constexpr auto share = 0.05F;
    auto setting = Setting::cube(8U, 0.025F, simulation_side_closed);
    const auto lit = setting.scene.air.temperature + 800.0F;
    setting.scene.fuel = gas;
    setting.sources = {given(setting.whole(), {.temperature = lit, .fuel = share}, 1e4F, {0.0F, 0.5F * frame})};
    const Fluid fluid{*this, setting};
    fluid.world.reach(0.5);
    const auto [coolest, hottest] = std::ranges::minmax(fluid.values(simulation_quantity_temperature));
    CHECK_THAT(hottest, WithinRel(lit + gas.heat / gas.heat_capacity * share, 0.02F));
    CHECK_THAT(coolest, WithinRel(hottest, 0.02F));
}

TEST_CASE_METHOD(Library, "a burner gives the heat of its fuel on coarse and fine cells, in a flame of one height", "[native][gpu][simulation]") {
    constexpr auto mass_rate = 0.12F;
    constexpr auto burner = ball({.x = 0.32F, .y = 0.06F, .z = 0.32F}, 0.05F);
    auto fuel = gas;
    fuel.gas_absorption = 0.5F;
    fuel.mixing = 1.0F;
    Setting hearth{
        .domain = {
            .size = {.x = 0.64F, .y = 1.28F, .z = 0.64F},
            .lower = {simulation_side_open, simulation_side_closed, simulation_side_open},
            .upper = {simulation_side_open, simulation_side_open, simulation_side_open}
        }
    };
    hearth.scene.fluid = weighty;
    hearth.scene.fuel = fuel;
    hearth.sources = {given(burner, {.fuel = 1.0F}, mass_rate, {0.0F, forever}, simulation_supply_added), given(burner, {.temperature = 1200.0F}, 20.0F, {0.0F, forever})};
    const auto burning = [&](std::size_t cells) {
        const auto cell = 0.64 / static_cast<double>(cells);
        hearth.resolution.cell = static_cast<float>(cell);
        const Fluid fluid{*this, hearth};
        std::vector<double> rows(2U * cells);
        std::ranges::for_each(std::views::iota(60, 120), [&](int at) {
            fluid.world.reach(at / 60.0);
            const auto heat = fluid.values(simulation_quantity_heat);
            std::ranges::for_each(std::views::indices(heat.size()), [&](std::size_t place) { rows[place / cells % rows.size()] += double{heat[place]}; });
        });
        std::vector<double> through(rows.size());
        std::inclusive_scan(rows.begin(), rows.end(), through.begin());
        const auto below = std::ranges::distance(through.begin(), std::ranges::lower_bound(through, 0.9 * through.back()));
        return std::array{through.back() * std::pow(cell, 3.0) / 60.0, static_cast<double>(below + 1) * cell};
    };
    const auto stated = 4.0 / 3.0 * std::numbers::pi * std::pow(0.05, 3.0) * double{hearth.scene.air.density * mass_rate * fuel.heat};
    const auto [coarse_heat, coarse_height] = burning(24U);
    const auto [fine_heat, fine_height] = burning(48U);
    CHECK_THAT(coarse_heat, WithinRel(stated, 0.15));
    CHECK_THAT(fine_heat, WithinRel(stated, 0.15));
    CHECK_THAT(coarse_height, WithinRel(fine_height, 0.3));
}

// --- [FIELDS]

TEST_CASE_METHOD(Library, "a picture gives a source its shape and color as it is seen, and what it drew feeds another flow on the same cells", "[native][gpu][simulation]") {
    constexpr packed_float3 corner{.x = 3.0F, .y = -1.0F, .z = 0.5F};
    const auto fed = [&](const field_picture& picture, field_lane lane, std::size_t member, std::uint32_t lanes, const simulation_fluid_source& source) {
        const field_node field{.type = field_kind_picture, .record = &picture};
        const field_control control{
            .field = 1U, .lane = lane, .offset = static_cast<std::uint32_t>(member), .lanes = lanes, .scalar = parameter_scalar_float32, .rows = offsetof(simulation_fluid_scene, sources) + 1U
        };
        Setting page{.domain = {.origin = corner, .size = {.x = 0.32F, .y = 0.32F, .z = 0.01F}}, .sources = {source}};
        page.resolution.cell = 0.01F;
        page.scene.follows = {.fields = &field, .field_count = 1U, .controls = &control, .control_count = 1U};
        Fluid fluid{*this, page};
        fluid.world.reach(double{frame});
        return fluid;
    };
    const packed_float3 middle{.x = corner.x + 0.16F, .y = corner.y + 0.16F, .z = corner.z + 0.005F};
    const auto red = filled(2U, 2U, [](NSUInteger column, NSUInteger row) static { return column + row == 0U ? std::array{1.0F, 0.0F, 0.0F, 1.0F} : std::array<float, 4>{}; });
    const field_picture drawn{.picture = {.texture = (__bridge void*)red, .content = field_picture_content_data, .form = field_picture_form_single, .slot = 0U}, .sampling = field_sampling_nearest};
    const auto first = fed(drawn,
        field_lane_each,
        offsetof(simulation_fluid_source, matter.color),
        3U,
        given({.field = 1U, .lane = field_lane_w, .center = middle, .extent = {.x = 0.16F, .y = 0.16F, .z = 0.01F}}, {.smoke = 1e-3F}, at_once, {0.0F, frame}));
    const auto smoke = first.values(simulation_quantity_smoke);
    const auto color = first.stored(simulation_quantity_color);
    const auto at = [](std::size_t column, std::size_t row) static { return column + 32U * row; };
    CHECK_THAT(smoke[at(8U, 24U)], WithinRel(1e-3F, 0.01F));
    CHECK_THAT(smoke[at(24U, 24U)] + smoke[at(8U, 8U)] + smoke[at(24U, 8U)], WithinAbs(0.0, 1e-6));
    CHECK_THAT(color[at(8U, 24U)][0], WithinRel(color[at(8U, 24U)][3], 0.01F));
    CHECK_THAT(color[at(8U, 24U)][1], WithinAbs(0.0, 1e-6));
    const auto shown = first.world.frame();
    const auto second = fed(first.volume(shown.get(), simulation_quantity_smoke),
        field_lane_x,
        offsetof(simulation_fluid_source, matter.smoke),
        1U,
        given({.center = middle, .extent = {.x = 0.32F, .y = 0.32F, .z = 0.01F}}, {.smoke = 1.0F}, at_once, {0.0F, frame}));
    CHECK_THAT(second.values(simulation_quantity_smoke), RangeEquals(smoke, [](float found, float stated) static { return std::abs(found - stated) < 5e-6F; }));
}

}
