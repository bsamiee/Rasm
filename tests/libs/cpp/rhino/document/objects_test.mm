#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <utility>

#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include "rhino/buffers.h"
#include "rhino/document/components.h"
#include "rhino/document/objects.h"
#include "rhino/errors.h"
#include "rhino/errors.hxx"
#include "rhino/geometry.hxx"
#include "rhino/identities.h"
#include "rhino_host/headless_document.hxx"
#include "testing/string_makers.hxx"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Replacing viewport overrides transfers every detail, drops stale settings and keeps the destination layer color", "[rhino][document]") {
    const auto plan = ON_CreateId();
    const auto section = ON_CreateId();
    const auto stale = ON_CreateId();
    ON_Layer source;
    source.SetPerViewportColor(plan, ON_Color::SaturatedRed);
    source.SetPerViewportPlotWeight(plan, -1.0);
    source.SetPerViewportPlotColor(section, ON_Color::SaturatedBlue);
    source.SetPerViewportVisible(section, false);
    ON_Layer target;
    target.SetColor(ON_Color::SaturatedGreen);
    target.SetPerViewportColor(stale, ON_Color::SaturatedBlue);
    target.SetPerViewportColor(section, ON_Color::SaturatedRed);
    const auto fingerprint = source.PerViewportSettingsCRC();
    const auto transfer = [](const ON_Layer& from, ON_Layer* to) static {
        std::uint32_t crc{};
        REQUIRE(rhino_layer_viewports_set(&from, to, &crc) == rhino_status_done);
        return crc;
    };
    CHECK(transfer(source, nullptr) == fingerprint);
    CHECK(transfer(source, &source) == fingerprint);
    REQUIRE(transfer(source, &target) == fingerprint);
    CHECK(target.PerViewportSettingsCRC() == fingerprint);
    CHECK_FALSE(target.HasPerViewportSettings(stale));
    CHECK(target.PerViewportColor(plan) == ON_Color::SaturatedRed);
    CHECK_THAT(target.PerViewportPlotWeight(plan), Catch::Matchers::WithinAbs(-1.0, 0.0));
    CHECK(target.PerViewportColor(section) == ON_Color::SaturatedGreen);
    CHECK(target.PerViewportPlotColor(section) == ON_Color::SaturatedBlue);
    CHECK_FALSE(target.PerViewportIsVisible(section));
    const ON_Layer empty;
    CHECK(transfer(empty, &target) == empty.PerViewportSettingsCRC());
    CHECK_FALSE(target.HasPerViewportSettings(ON_nil_uuid));
    CHECK(target.Color() == ON_Color::SaturatedGreen);
    CHECK(source.PerViewportSettingsCRC() == fingerprint);
}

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

TEST_CASE("Clearing the default display mode keeps every viewport mode in its order, and what hides an object in a detail", "[rhino][document]") {
    const auto reference = [](const ON_UUID& viewport, const ON_UUID& mode) static {
        ON_DisplayMaterialRef held;
        held.m_viewport_id = viewport;
        held.m_display_material_id = mode;
        return held;
    };
    const std::array stated{
        reference(ON_CreateId(), ON_CreateId()),
        reference(ON_nil_uuid, ON_CreateId()),
        reference(ON_CreateId(), ON_DisplayMaterialRef::m_invisible_in_detail_id),
        reference(ON_CreateId(), ON_CreateId()),
        reference(ON_nil_uuid, ON_CreateId())
    };
    ON_3dmObjectAttributes attributes;
    attributes.m_dmref.Append(static_cast<int>(stated.size()), stated.data());
    constexpr rhino_attributes_edit clear{.kind = rhino_attributes_edit_kind_display_mode, .decal_crc = 0U, .data = {.display_mode = {}}};
    std::uint32_t decal{};
    REQUIRE(rhino_attributes_edit_apply(&attributes, &clear, &decal) == rhino_status_done);
    const auto ids = [](const ON_DisplayMaterialRef& ref) static { return std::pair{ref.m_viewport_id, ref.m_display_material_id}; };
    CHECK(std::ranges::equal(attributes.m_dmref, std::array{stated[0], stated[2], stated[3]}, {}, ids, ids));
}

TEST_CASE("An unreadable archive and a different object type have distinct refusals", "[rhino][document]") {
    const auto version = ON_BinaryArchive::CurrentArchiveVersion();
    ON_Write3dmBufferArchive archive{0U, 0U, version, ON_BinaryArchive::ArchiveOpenNURBSVersionToWrite(static_cast<unsigned int>(version), ON::Version())};
    REQUIRE(archive.WriteObject(ON_Point{ON_3dPoint::Origin}));
    const auto size = archive.SizeOfArchive();
    const auto [count, expected] = GENERATE_COPY(table<std::size_t, rhino::values::Rhino_error>({{size, rhino::values::Rhino_error::mismatched}, {1UZ, rhino::values::Rhino_error::invalid}}));
    CAPTURE(count);
    const auto read = rhino::values::archived<ON_3dmObjectAttributes>(
        {.data = static_cast<const std::uint8_t*>(archive.Buffer()), .count = count, .version = archive.Archive3dmVersion(), .opennurbs = archive.ArchiveOpenNURBSVersion()});
    CHECK(read.transform([](const std::unique_ptr<ON_3dmObjectAttributes>&) static {}) == std::unexpected{expected});
}
