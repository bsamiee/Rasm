#include <algorithm>
#include <array>
#include <cstddef>
#include <span>
#include <string>
#include <string_view>

#include <catch2/catch_test_macros.hpp>

#include "graphics/materials/design.h"
#include "graphics/materials/limits/answers.hxx"
#include "graphics/scheduling/queue.h"
#include "materials/answers.hxx"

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

TEST_CASE("changes between designs are counted in full and written as far as there is room", "[materials][layouts]") {
    const auto first = material::design_of(R"({"formed": [{"stage": "material_matrix", "mottle": 0.2}], "variants": {"a": {"edits": {"formed.0.mottle": 0.2, "formed.0.pitch": 0.01}}}})");
    const auto second = material::design_of(R"({"formed": [{"stage": "material_matrix", "mottle": 0.4}], "variants": {"a": {"edits": {"formed.0.pitch": 0.01, "formed.0.mottle": 0.2}}}})");
    const auto read = [](const auto& one, const auto& other, std::span<const char*> places) static {
        std::size_t count = 99UZ;
        material::finished(test::material::answer(material_design_changes_read, one.get(), other.get(), places.data(), places.size(), &count));
        return count;
    };
    static constexpr const char* untouched = "untouched";
    std::array places{untouched, untouched, untouched};
    CHECK(read(first, first, {}) == 0UZ);
    CHECK(read(first, second, {}) == 2UZ);
    CHECK(read(first, second, std::span{places}.first(1)) == 2UZ);
    CHECK(std::ranges::count(places, untouched) == 2);
    CHECK(read(first, second, std::span{places}.first(2)) == 2UZ);
    CHECK(std::ranges::equal(places, std::array<std::string_view, 3>{"formed[0].mottle", "variants.a.edits", untouched}));

    std::size_t count = 7UZ;
    CHECK(test::material::answer(material_design_changes_read, first.get(), second.get(), static_cast<const char**>(nullptr), 1UZ, &count).status != scheduling_status_done);
    CHECK(count == 7UZ);
}
