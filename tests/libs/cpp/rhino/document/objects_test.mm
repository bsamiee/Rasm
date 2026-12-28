#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <optional>
#include <utility>
#include <vector>

#include "rhino/document/objects.h"
#include "rhino_host/headless_document.hpp"
#include "rhino_host/library_session.hpp"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto remove_default(const ON_Object& object, rhino_rows receiver, std::optional<std::size_t> limit = std::nullopt) -> rhino_status {
    const auto version = ON_BinaryArchive::CurrentArchiveVersion();
    ON_Write3dmBufferArchive archive{0U, 0U, version, ON_BinaryArchive::ArchiveOpenNURBSVersionToWrite(static_cast<unsigned int>(version), ON::Version())};
    REQUIRE(archive.WriteObject(object));
    const auto size = archive.SizeOfArchive();
    return rhino_default_override_remove({.data = static_cast<const std::uint8_t*>(archive.Buffer()),
                                             .count = std::min(size, limit.value_or(size)),
                                             .version = archive.Archive3dmVersion(),
                                             .opennurbs = archive.ArchiveOpenNURBSVersion()},
        receiver);
}

}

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
    const rhino_rows receiver{.context = static_cast<void*>(&placed), .receive = [](void* context, const void*, std::size_t) static {
                                  auto*& owner = *static_cast<CRhinoObject**>(context);
                                  owner->Document()->PurgeObject(owner);
                              }};
    rhino_uuid reported{};
    CHECK(rhino_captives_read(object, &reported, receiver) == rhino_status_done);
    CHECK(placed == nullptr);
    CHECK(std::bit_cast<ON_UUID>(reported) == id);
}

TEST_CASE("An unreadable archive and a different object type have distinct refusals and publish no edited bytes", "[rhino][document]") {
    ON::Begin();
    const auto [limit, expected] = GENERATE(table<std::optional<std::size_t>, rhino_status>({{std::nullopt, rhino_status_mismatched}, {1UZ, rhino_status_invalid}}));
    CAPTURE(limit);
    unsigned publications{};
    CHECK(remove_default(ON_Point{ON_3dPoint::Origin}, test::counting_rows(publications), limit) == expected);
    CHECK(publications == 0U);
}

TEST_CASE("Removing default display overrides keeps every viewport material in its order in the reopened attributes", "[rhino][document]") {
    ON::Begin();
    ON_3dmObjectAttributes attributes;
    attributes.m_uuid = ON_CreateId();
    const auto reference = [](const ON_UUID& viewport) static {
        ON_DisplayMaterialRef held;
        held.m_viewport_id = viewport;
        held.m_display_material_id = ON_CreateId();
        return held;
    };
    const std::array stated{reference(ON_CreateId()), reference(ON_nil_uuid), reference(ON_CreateId()), reference(ON_nil_uuid)};
    attributes.m_dmref.Append(static_cast<int>(stated.size()), stated.data());
    REQUIRE(attributes.m_dmref.Count() == static_cast<int>(stated.size()));
    std::vector<std::unique_ptr<ON_Object>> decoded;
    constexpr auto reopen = [](const rhino_archive& item) static {
        ON_Read3dmBufferArchive reader{item.count, item.data, false, item.version, item.opennurbs};
        std::unique_ptr<ON_Object> object;
        const int read = reader.ReadObject(std::out_ptr(object));
        return read == 1 ? std::move(object) : nullptr;
    };
    REQUIRE(remove_default(attributes, test::collecting_rows<rhino_archive, reopen>(decoded)) == rhino_status_done);
    REQUIRE(decoded.size() == 1U);
    const auto* reopened = ON_3dmObjectAttributes::Cast(decoded.front().get());
    REQUIRE(reopened != nullptr);
    CHECK(reopened->m_uuid == attributes.m_uuid);
    const auto ids = [](const ON_DisplayMaterialRef& ref) static { return std::pair{ref.m_viewport_id, ref.m_display_material_id}; };
    CHECK(std::ranges::equal(reopened->m_dmref, std::array{stated[0], stated[2]}, {}, ids, ids));
}
