#include <catch2/catch_test_macros.hpp>

#include "rhino/headless_document.hpp"
#include "rhino/interactive/hosts/grips.hpp"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Replacing a grip registration revokes the old token", "[unit][rhino][grips][host]") {
    ON::Begin();
    const auto id = ON_CreateId();
    rhino::interactive::hosts::Grips state{id};
    const CRhinoObjectGrips grips{CRhinoGripObject::custom_grip};
    const auto first = state.allocate_token();
    const auto second = state.allocate_token();
    state.register_grips(grips, first);
    REQUIRE(state.owns_grips(grips, first));
    CHECK_FALSE(state.owns_grips(grips, second));
    state.register_grips(grips, second);
    CHECK_FALSE(state.owns_grips(grips, first));
    CHECK(state.owns_grips(grips, second));
    state.unregister_grips(grips);
    CHECK_FALSE(state.owns_grips(grips, second));
}

TEST_CASE("A registered grip enabler remains usable after the owning state is destroyed", "[unit][rhino][grips][host]") {
    ON::Begin();
    const auto id = ON_CreateId();
    CRhinoGripsEnabler* registered = nullptr;
    {
        const rhino::interactive::hosts::Grips state{id};
        registered = RhinoApp().FindGripsEnabler(id);
    }
    REQUIRE(registered != nullptr);
    REQUIRE(RhinoApp().FindGripsEnabler(id) == registered);
    const test::Headless_document opened;
    REQUIRE(opened.ready());
    const ON_Line line{ON_3dPoint{1.0, 2.0, 3.0}, ON_3dPoint{4.0, 7.0, 11.0}};
    CRhinoCurveObject* const object = opened.document()->AddCurveObject(line);
    REQUIRE(object != nullptr);
    REQUIRE(object->GripsOn() == 0);
    registered->TurnOnGrips(object);
    CHECK(object->GripsOn() == CRhinoGripObject::curve_cv_grip);
    object->EnableGrips(false);

    const rhino::interactive::hosts::Grips reopened{id};
    auto* const reopened_enabler = RhinoApp().FindGripsEnabler(id);
    REQUIRE(reopened_enabler != nullptr);
    reopened_enabler->TurnOnGrips(object);
    CHECK(object->GripsOn() == CRhinoGripObject::curve_cv_grip);
}
