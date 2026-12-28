#include <RhRdkPlugIn.h>
#include <catch2/catch_test_macros.hpp>

#include <utility>

#include "rhino/errors.h"
#include "rhino/identities.h"
#include "rhino/render/contents.h"
#include "rhino_host/headless_document.hpp"
#include "rhino_host/library_session.hpp"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(test::Headless_document, "A headless document has no editor selection, and a point in it needs no texture baking", test::Headless_document::tags) {
    REQUIRE(ready());
    REQUIRE(RhRdkIsAvailable());
    unsigned deliveries{};
    CHECK(rhino_content_selection_read(serial(), rhino_content_kind_material, test::counting_rows(deliveries)) == rhino_status_declined);
    CHECK(deliveries == 0U);
    const CRhinoObject* const placed = document()->AddPointObject(ON_3dPoint::Origin);
    REQUIRE(placed != nullptr);
    const rhino_bake_surface surface{.document = serial(), .object = placed->RuntimeSerialNumber()};
    rhino_bake_need need{.needed = true, .double_sided = true};
    CHECK(rhino_texture_bake_need_read(&surface, std::to_underlying(eRhRdkBakingFunctions::kNone), {}, &need) == rhino_status_done);
    CHECK_FALSE(need.needed);
    CHECK_FALSE(need.double_sided);
}
