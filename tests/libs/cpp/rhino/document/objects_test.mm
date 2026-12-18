#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <algorithm>
#include <cstdint>
#include <memory>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/document/objects.h"
#include "rhino/values/arguments.hpp"

// --- [TESTS] ---------------------------------------------------------------------------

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

TEST_CASE("Removing a default display override preserves viewport materials in the reopened attributes", "[rhino][document]") {
    ON::Begin();
    ON_3dmObjectAttributes attributes;
    attributes.m_uuid = ON_CreateId();
    ON_DisplayMaterialRef fallback;
    fallback.m_viewport_id = ON_nil_uuid;
    fallback.m_display_material_id = ON_CreateId();
    attributes.m_dmref.Append(fallback);
    REQUIRE(attributes.m_dmref.Count() == 1);
    ON_DisplayMaterialRef local;
    local.m_viewport_id = ON_CreateId();
    local.m_display_material_id = ON_CreateId();
    attributes.m_dmref.Append(local);
    REQUIRE(attributes.m_dmref.Count() == 2);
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
    CHECK(reopened->m_uuid == attributes.m_uuid);
    CHECK_FALSE(reopened->FindDisplayMaterialId(ON_nil_uuid));
    ON_UUID material{};
    REQUIRE(reopened->FindDisplayMaterialId(local.m_viewport_id, &material));
    CHECK(material == local.m_display_material_id);
}
