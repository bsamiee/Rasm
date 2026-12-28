#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <tuple>
#include <utility>
#include <vector>

#include "rhino/document/components.h"
#include "rhino/document/objects.h"
#include "rhino_host/headless_document.hpp"
#include "rhino_host/library_session.hpp"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(test::Headless_document, "Captive enumeration returns the original control id even when the receiver purges it", test::Headless_document::tags) {
    REQUIRE(ready());
    ON_MorphControl shape;
    shape.m_varient = 1;
    const ON_LineCurve line{ON_3dPoint::Origin, ON_3dPoint{1.0, 0.0, 0.0}};
    REQUIRE(line.GetNurbForm(shape.m_nurbs_curve0) != 0);
    shape.m_nurbs_curve = shape.m_nurbs_curve0;
    shape.m_nurbs_curve_domain = shape.m_nurbs_curve0.Domain();
    auto control = std::make_unique<CRhinoMorphControl>();
    REQUIRE(control->SetControl(shape));
    REQUIRE(document()->AddObject(control.get()));
    CRhinoObject* placed = control.release();
    const auto id = placed->ModelObjectId();
    const rhino_object object{.document = serial(), .id = std::bit_cast<rhino_uuid>(id)};
    const rhino_rows receiver{.context = static_cast<void*>(&placed), .receive = [](void* context, const void*, std::size_t, ON_Geometry**) static {
                                  auto*& owner = *static_cast<CRhinoObject**>(context);
                                  owner->Document()->PurgeObject(owner);
                                  return rhino_status_done;
                              }};
    rhino_uuid reported{};
    CHECK(rhino_captives_read(object, &reported, receiver) == rhino_status_done);
    CHECK(placed == nullptr);
    CHECK(std::bit_cast<ON_UUID>(reported) == id);
}

TEST_CASE("Clearing the default display mode keeps the mode of every viewport and what hides an object in a detail", "[rhino][document]") {
    ON::Begin();
    ON_3dmObjectAttributes attributes;
    const auto reference = [](const ON_UUID& viewport, const ON_UUID& mode) static {
        ON_DisplayMaterialRef held;
        held.m_viewport_id = viewport;
        held.m_display_material_id = mode;
        return held;
    };
    const auto hidden = reference(ON_CreateId(), ON_DisplayMaterialRef::m_invisible_in_detail_id);
    const std::array stated{reference(ON_CreateId(), ON_CreateId()), reference(ON_nil_uuid, ON_CreateId()), hidden, reference(ON_CreateId(), ON_CreateId())};
    attributes.m_dmref.Append(static_cast<int>(stated.size()), stated.data());
    const ON_3dmObjectAttributes plain;
    REQUIRE(rhino_attributes_display_mode_set(&attributes, {}, {}) == rhino_status_done);
    const auto ids = [](const ON_DisplayMaterialRef& ref) static { return std::pair{ref.m_viewport_id, ref.m_display_material_id}; };
    CHECK(std::ranges::equal(attributes.m_dmref, std::array{stated[0], stated[2], stated[3]}, {}, ids, ids));

    constexpr auto row = [](const rhino_display_mode_override& held) static { return std::tuple{held.attributes, std::bit_cast<ON_UUID>(held.viewport), std::bit_cast<ON_UUID>(held.mode)}; };
    std::vector<std::tuple<std::uint32_t, ON_UUID, ON_UUID>> read;
    const std::array<const void*, 2> selection{&plain, &attributes};
    REQUIRE(rhino_attributes_display_modes_read(selection.data(), selection.size(), test::collecting_rows<rhino_display_mode_override, row>(read)) == rhino_status_done);
    CHECK(read == std::vector{std::tuple{1U, stated[0].m_viewport_id, stated[0].m_display_material_id}, std::tuple{1U, stated[3].m_viewport_id, stated[3].m_display_material_id}});
}

TEST_CASE("A display mode is refused on anything but attributes", "[rhino][document]") {
    ON::Begin();
    ON_Point point{ON_3dPoint::Origin};
    unsigned publications{};
    const std::array<const void*, 1> selection{&point};
    CHECK(rhino_attributes_display_mode_set(&point, {}, {}) == rhino_status_mismatched);
    CHECK(rhino_attributes_display_modes_read(selection.data(), selection.size(), test::counting_rows(publications)) == rhino_status_mismatched);
    CHECK(publications == 0U);
}
