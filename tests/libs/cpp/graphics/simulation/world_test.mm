#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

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

}
