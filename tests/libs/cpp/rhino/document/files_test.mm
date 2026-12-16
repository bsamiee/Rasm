#include <boost/scope/scope_exit.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <cstdint>
#include <filesystem>
#include <ranges>
#include <span>
#include <system_error>
#include <vector>

#include "rhino/document/files.h"
#include "rhino/headless_document.hpp"
#include "rhino/values/arguments.hpp"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(test::Headless_document, "Exporting a selection saves only its geometry and leaves the source dirty", "[rhino][document]") {
    REQUIRE(ready());
    const ON_3dPoint position{1.5, -7.0, 4.0};
    const auto* selected = document->AddPointObject(position);
    REQUIRE(selected != nullptr);
    const auto id = selected->ModelObjectId();
    REQUIRE(document->AddPointObject(ON_3dPoint::Origin) != nullptr);
    REQUIRE(selected->Select(true) != 0);
    document->SetModifiedFlag(true);
    const auto source_path = document->GetPathName();
    const bool was_modified = document->IsModified() != 0;

    ON_String name;
    const auto directory = std::filesystem::temp_directory_path() / ON_UuidToString(ON_CreateId(), name);
    REQUIRE(std::filesystem::create_directory(directory));
    const auto cleanup = boost::scope::make_scope_exit([&] noexcept {
        std::error_code error;
        std::filesystem::remove_all(directory, error);
    });
    const auto file = directory / "模型.3dm";
    const std::vector<std::uint16_t> path{std::from_range, file.u16string()};
    CRhinoFileWriteOptions options;
    REQUIRE(options.SetUseBatchMode(true));
    REQUIRE(options.SetUpdateDocumentPath(true));
    REQUIRE(options.SetSelectedObjectFilter(true));
    const rhino_write_request request{
        .options = &options,
        .target = {.units = path.data(), .count = path.size()},
        .stated = rhino_write_flags_temporary_file,
        .values = rhino_write_flags_temporary_file,
        .document = ownership.get(),
        .reserved = 0U
    };
    std::vector<bool> receipts;
    const rhino_rows writes{.context = &receipts, .receive = [](void* context, const void* rows, std::size_t count) {
                                const auto batch = rhino::values::elements_of(static_cast<const rhino_file_write*>(rows), count).value();
                                static_cast<std::vector<bool>*>(context)->append_range(batch | std::views::transform([](const rhino_file_write& write) static {
                                    return write.accepted && write.facts.selected && write.facts.destination == rhino_write_destination_export && write.facts.state == rhino_write_state_succeeded;
                                }));
                            }};
    REQUIRE(rhino_document_file_write(&request, writes) == rhino_status_done);
    CHECK(receipts == std::vector{true});
    CAPTURE(was_modified);
    CHECK(document->IsModified() != 0);
    CHECK(document->GetPathName().EqualOrdinal(source_path, false));

    ONX_Model reopened;
    REQUIRE(reopened.Read(file.c_str()));
    CHECK(reopened.ActiveComponentCount(ON_ModelComponent::Type::ModelGeometry) == 1U);
    const auto reference = reopened.ModelGeometryFromId(id);
    const auto* component = ON_ModelGeometryComponent::FromModelComponentRef(reference, nullptr);
    REQUIRE(component != nullptr);
    const auto* point = ON_Point::Cast(component->Geometry(nullptr));
    REQUIRE(point != nullptr);
    CHECK_THAT(point->point.DistanceTo(position), Catch::Matchers::WithinAbs(0.0, ON_ZERO_TOLERANCE));
}
