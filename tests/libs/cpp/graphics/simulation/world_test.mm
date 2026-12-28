#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <cstdint>

#include "library.hpp"

namespace {

using test::simulation::Fluid;
using test::simulation::Library;
using test::simulation::plume;

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(Library, "a time shows the same matter on every way there, whatever is kept between", "[native][gpu][simulation]") {
    auto setting = plume(simulation_solver_automatic, GENERATE(false, true));
    setting.clock.history = GENERATE(0ULL, 1ULL << 22U, 1ULL << 30U);
    const Fluid fluid{*this, setting};
    const auto first = fluid.at(0.2, simulation_quantity_smoke);
    const auto later = fluid.at(0.4, simulation_quantity_smoke);
    CHECK(later != first);
    CHECK(fluid.at(0.2, simulation_quantity_smoke) == first);
    CHECK(fluid.at(0.4, simulation_quantity_smoke) == later);
    fluid.world.reach(0.1);
    CHECK(fluid.at(0.5, simulation_quantity_smoke) == Fluid{*this, setting}.at(0.5, simulation_quantity_smoke));
}

TEST_CASE_METHOD(Library, "an edit holds from the first new frame, or from the present one where the time stays", "[native][gpu][simulation]") {
    constexpr auto edited = 12 / 60.0;
    constexpr auto shown = 24 / 60.0;
    const auto stays = GENERATE(false, true);
    const auto next = edited + (stays ? 0.0 : 1.0 / 60.0);
    const auto calm = plume(simulation_solver_automatic, true);
    auto windy = calm;
    windy.scene.fluid.wind = {.x = 2.0F, .y = 0.0F, .z = 0.0F};
    windy.scene.fluid.drag = 4.0F;
    const Fluid once{*this, calm};
    once.world.reach(next - 1.0 / 60.0);
    once.edit(windy);
    const Fluid scrubbed{*this, calm};
    const auto still = scrubbed.at(shown, simulation_quantity_smoke);
    const auto before = scrubbed.at(edited, simulation_quantity_smoke);
    scrubbed.edit(windy);
    CHECK(scrubbed.at(next, simulation_quantity_smoke) == once.at(next, simulation_quantity_smoke));
    CHECK((scrubbed.at(edited, simulation_quantity_smoke) == before) != stays);
    const auto later = scrubbed.at(shown, simulation_quantity_smoke);
    CHECK(later != still);
    CHECK(later == once.at(shown, simulation_quantity_smoke));
}

TEST_CASE_METHOD(Library, "a frame keeps what it held while the world goes on, goes back and lets its solver go", "[native][gpu][simulation]") {
    auto setting = plume(simulation_solver_automatic, true);
    setting.clock.history = 0U;
    Fluid fluid{*this, setting};
    fluid.world.reach(0.2);
    const auto frame = fluid.world.frame();
    const auto texture = (__bridge id<MTLTexture>)fluid.volume(frame.get(), simulation_quantity_smoke).picture.texture;
    const auto shown = read(texture);
    fluid.world.reach(0.25);
    CHECK(read(texture) == shown);
    fluid.world.reach(0.1);
    CHECK(read(texture) == shown);
    fluid.held.reset();
    fluid.world.reach(0.3);
    CHECK(read(texture) == shown);
}

TEST_CASE_METHOD(Library, "a stopped replay leaves the world where it stood and ends as one that ran through", "[native][gpu][simulation]") {
    constexpr std::uint32_t cancelled = 1U;
    const auto setting = plume(simulation_solver_automatic, true);
    const Fluid stopped{*this, setting};
    const auto first = stopped.at(0.1, simulation_quantity_smoke);
    CHECK(stopped.world.advance(0.4, &cancelled) == scheduling_status_cancelled);
    CHECK(stopped.stored(simulation_quantity_smoke) == first);
    CHECK(stopped.at(0.4, simulation_quantity_smoke) == Fluid{*this, setting}.at(0.4, simulation_quantity_smoke));
}

TEST_CASE_METHOD(Library, "a frame that read a passing texture is never solved again", "[native][gpu][simulation]") {
    auto setting = plume(simulation_solver_automatic, false);
    setting.clock.history = 0U;
    setting.scene.passing = 1U;
    const Fluid fluid{*this, setting};
    fluid.world.reach(0.2);
    const auto earliest = simulation_world_earliest_read(fluid.world.held.get());
    CHECK(earliest > 0.1);
    CHECK(fluid.world.advance(0.1) == scheduling_status_missing);
    CHECK(fluid.world.advance(earliest) == scheduling_status_done);
    CHECK(fluid.world.advance(0.3) == scheduling_status_done);
}

}
