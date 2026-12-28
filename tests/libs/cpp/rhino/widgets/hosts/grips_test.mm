#include <catch2/catch_test_macros.hpp>

#include "rhino/widgets/hosts/grips.hpp"
#include "rhino_host/headless_document.hpp"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(test::Headless_document, "The grips enabler Rhino keeps for good outlives its session and serves the next one", test::Headless_document::tags) {
    REQUIRE(ready());
    const auto id = ON_CreateId();
    const auto registered = [&id] {
        const rhino::widgets::Grips closed{id};
        return RhinoApp().FindGripsEnabler(id);
    };
    const auto* const enabler = registered();
    REQUIRE(enabler != nullptr);
    CHECK(registered() == enabler);
    auto* const object = document()->AddCurveObject(ON_Line{ON_3dPoint{1.0, 2.0, 3.0}, ON_3dPoint{4.0, 7.0, 11.0}});
    REQUIRE(object != nullptr);
    REQUIRE(object->GripsOn() == 0);
    enabler->TurnOnGrips(object);
    CHECK(object->GripsOn() == CRhinoGripObject::curve_cv_grip);
}
