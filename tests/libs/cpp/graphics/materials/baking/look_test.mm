#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <ranges>
#include <string_view>
#include <vector>

#include "materials/appearance.hpp"
#include "materials/library.hpp"
#include "materials/references.hpp"
#include "metal/compute_harness.hpp"

namespace material {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("a material is nearer its own reference than most other substances are", "[native][materials]") {
    [[clang::no_destroy]] static const auto references = test::appearance::read_references(MATERIAL_REFERENCES);
    REQUIRE(references);
    [[clang::no_destroy]] static const auto library = test::metal::checked(test::material::Library::open());
    const auto family = [](std::string_view name) static { return name.substr(0U, name.find('/')); };
    std::ranges::for_each(references->pairings, [&](const auto& pairing) {
        const auto& [name, looks] = pairing;
        DYNAMIC_SECTION(name) {
            const auto reference = references->reference(name);
            CAPTURE(name, looks.look);
            REQUIRE(reference);
            const auto made = test::metal::checked(library.chain(name).and_then([&](const std::vector<test::material::Node>& chain) { return library.appearance(chain); }));
            const float ours = test::appearance::differences(*reference, made).distance();
            auto others = references->surfaces | std::views::filter([&](const auto& held) { return family(held.first) != family(looks.look); }) | std::views::transform([&](const auto& held) {
                return test::appearance::differences(*reference, test::appearance::trusted(held.second, held.second)).distance();
            }) | std::ranges::to<std::vector>();
            std::ranges::sort(others);
            REQUIRE_FALSE(others.empty());
            CAPTURE(ours, made.roughness_from_color, made.height_from_color);
            CHECK(ours < others[others.size() / 4U]);
            CHECK_FALSE(made.roughness_from_color > 0.9F);
            CHECK_FALSE(made.height_from_color > 0.9F);
        }
    });
}

}
