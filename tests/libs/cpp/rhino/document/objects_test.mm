#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/document/objects.h"
#include "rhino/headless_document.hpp"
#include "rhino/values/arguments.hpp"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(test::Headless_document, "Captive enumeration returns the original control id even when the receiver purges it", "[rhino][document]") {
    REQUIRE(ready());
    ON_MorphControl shape;
    shape.m_varient = 1;
    const ON_LineCurve line{ON_3dPoint::Origin, ON_3dPoint{1.0, 0.0, 0.0}};
    REQUIRE(line.GetNurbForm(shape.m_nurbs_curve0) != 0);
    shape.m_nurbs_curve = shape.m_nurbs_curve0;
    shape.m_nurbs_curve_domain = shape.m_nurbs_curve0.Domain();
    auto control = std::make_unique<CRhinoMorphControl>();
    REQUIRE(control->SetControl(shape));
    REQUIRE(document->AddObject(control.get()));
    CRhinoObject* placed = control.release();
    const auto id = placed->ModelObjectId();
    const rhino_object object{.document = ownership.get(), .id = std::bit_cast<rhino_uuid>(id)};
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
    const auto truncated = GENERATE(false, true);
    const auto version = ON_BinaryArchive::CurrentArchiveVersion();
    ON_Write3dmBufferArchive archive{0U, 0U, version, ON_BinaryArchive::ArchiveOpenNURBSVersionToWrite(static_cast<unsigned int>(version), ON::Version())};
    REQUIRE(archive.WriteObject(ON_Point{ON_3dPoint::Origin}));
    const rhino_archive staged{
        .data = static_cast<const std::uint8_t*>(archive.Buffer()),
        .count = truncated ? 1UZ : archive.SizeOfArchive(),
        .version = archive.Archive3dmVersion(),
        .opennurbs = archive.ArchiveOpenNURBSVersion()
    };
    unsigned publications{};
    const rhino_rows edited{.context = &publications, .receive = [](void* context, const void*, std::size_t) { ++*static_cast<unsigned*>(context); }};
    CHECK(rhino_default_override_remove(staged, edited) == (truncated ? rhino_status_invalid : rhino_status_mismatched));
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
    std::ranges::for_each(stated, [&attributes](const ON_DisplayMaterialRef& held) { attributes.m_dmref.Append(held); });
    REQUIRE(attributes.m_dmref.Count() == static_cast<int>(stated.size()));
    const auto version = ON_BinaryArchive::CurrentArchiveVersion();
    ON_Write3dmBufferArchive archive{0U, 0U, version, ON_BinaryArchive::ArchiveOpenNURBSVersionToWrite(static_cast<unsigned int>(version), ON::Version())};
    REQUIRE(archive.WriteObject(attributes));
    const rhino_archive staged{
        .data = static_cast<const std::uint8_t*>(archive.Buffer()), .count = archive.SizeOfArchive(), .version = archive.Archive3dmVersion(), .opennurbs = archive.ArchiveOpenNURBSVersion()
    };
    std::vector<std::unique_ptr<ON_Object>> decoded;
    const rhino_rows edited{.context = &decoded, .receive = [](void* context, const void* rows, std::size_t count) {
                                const auto archives = rhino::values::elements_of(static_cast<const rhino_archive*>(rows), count);
                                REQUIRE(archives.has_value());
                                std::ranges::for_each(*archives, [context](const rhino_archive& item) {
                                    ON_Read3dmBufferArchive reader{item.count, item.data, false, item.version, item.opennurbs};
                                    ON_Object* object{};
                                    const int read = reader.ReadObject(&object);
                                    std::unique_ptr<ON_Object> owned{object};
                                    static_cast<decltype(decoded)*>(context)->push_back(read == 1 ? std::move(owned) : nullptr);
                                });
                            }};
    REQUIRE(rhino_default_override_remove(staged, edited) == rhino_status_done);
    REQUIRE(decoded.size() == 1U);
    const auto* reopened = ON_3dmObjectAttributes::Cast(decoded.front().get());
    REQUIRE(reopened != nullptr);
    const auto pairs_of = [](const auto& refs) static {
        return refs | std::views::transform([](const ON_DisplayMaterialRef& held) static { return std::pair{held.m_viewport_id, held.m_display_material_id}; }) | std::ranges::to<std::vector>();
    };
    CHECK(reopened->m_uuid == attributes.m_uuid);
    CHECK(pairs_of(reopened->m_dmref) == pairs_of(std::array{stated[0], stated[2]}));
}
