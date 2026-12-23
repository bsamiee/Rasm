#include <catch2/catch_test_macros.hpp>

#include "rhino/headless_document.hpp"
#include "rhino/interactive/hosts/grips.hpp"
#include "rhino/values/arguments.hpp"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Replacing a grip registration revokes the old token", "[unit][rhino][grips][host]") {
    ON::Begin();
    rhino::interactive::hosts::Grips state{ON_CreateId()};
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

TEST_CASE_METHOD(test::Headless_document, "A registered grip enabler remains usable after the owning state is destroyed", "[isolated][unit][rhino][grips][host]") {
    REQUIRE(ready());
    const auto id = ON_CreateId();
    const auto registered = [&id] {
        const rhino::interactive::hosts::Grips state{id};
        return rhino::values::borrowed(RhinoApp().FindGripsEnabler(id));
    }();
    REQUIRE(registered.has_value());
    REQUIRE(RhinoApp().FindGripsEnabler(id) == &*registered);
    auto* const object = document()->AddCurveObject(ON_Line{ON_3dPoint{1.0, 2.0, 3.0}, ON_3dPoint{4.0, 7.0, 11.0}});
    REQUIRE(object != nullptr);
    REQUIRE(object->GripsOn() == 0);
    const auto exercise = [object](const auto& enabler) {
        enabler.TurnOnGrips(object);
        CHECK(object->GripsOn() == CRhinoGripObject::curve_cv_grip);
        object->EnableGrips(false);
    };
    exercise(*registered);

    const rhino::interactive::hosts::Grips reopened{id};
    const auto* const reopened_enabler = RhinoApp().FindGripsEnabler(id);
    REQUIRE(reopened_enabler == &*registered);
    exercise(*reopened_enabler);
}
