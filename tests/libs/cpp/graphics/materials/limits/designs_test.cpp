#include <catch2/catch_test_macros.hpp>

#include <string>

#include "graphics/materials/interface.h"
#include "graphics/materials/limits/answers.hpp"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("a bond written as the library writes its own keeps the kind, the joint and the inside of every listed brick", "[materials][layouts]") {
    const auto wall = material::design_of(R"({"formed": [{"stage": "material_fired_clay", "units": {"size": [0.24, 0.065], "bond": {
        "kinds": ["header", "stretcher", "squint"], "joints": ["bed", "perpend"], "divisions": [{"base": "courses", "units": ["stretching_course"]}, "stretchers"]
    }}}]})");
    const std::string text{material_design_text_read(wall.get())};

    CHECK(text.contains(R"("kind": "stretcher")"));
    CHECK(text.contains(R"("joint": "perpend")"));
    CHECK(text.contains(R"("inside": "stretchers")"));
    CHECK(material_design_text_read(material::design_of(text).get()) == text);
}
