#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <functional>
#include <memory>

#include "graphics/simulation/waves.h"
#include "library.hxx"
#include "metal/operation.hxx"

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

TEST_CASE_METHOD(Library, "a scene keeps the picture of a frame it names after the frame is let go", "[native][gpu][simulation]") {
    auto setting = plume(simulation_solver_automatic, false);
    setting.clock.history = 0U;
    const Fluid fluid{*this, setting};
    fluid.world.reach(0.1);
    auto shown = fluid.world.frame();
    const id<MTLTexture> followed = (__bridge id<MTLTexture>)test::simulation::World::volume(simulation_fluid_field_read, fluid.held, *shown, simulation_quantity_smoke).picture.texture;
    const simulation_wave_scene scene{.speed = 1.0F, .forcing = followed};
    std::unique_ptr<simulation_waves, std::constant_wrapper<simulation_waves_destroy>> waves;
    test::metal::done(simulation_waves_create, fluid.world.held.get(), &setting.domain, setting.resolution.cell, &scene, std::out_ptr(waves));
    shown.reset();
    const auto first = read(followed);
    fluid.world.reach(0.4);
    CHECK(read(followed) == first);
}

}
