#include <catch2/catch_test_macros.hpp>

#include <bit>
#include <cstddef>
#include <cstdint>
#include <limits>

#include "rhino/document/annotation.h"
#include "rhino/document/objects.h"
#include "rhino/values/errors.h"
#include "rhino/values/records.h"

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr rasm_rhino_uuid product{.data1 = 0x395173BEU, .data2 = 0xE221U, .data3 = 0x45F3U, .data4 = {0x85U, 0x31U, 0x2AU, 0x0BU, 0x68U, 0xC9U, 0xD1U, 0x04U}};
constexpr std::uint32_t limit = std::numeric_limits<std::uint32_t>::max();

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Missing document and object refusals clear value outputs without changing caller arrays", "[abi][rhino][document]") {
    ON::Begin();
    rasm_rhino_uuid layer = product;
    CHECK(rasm_rhino_dimension_layer_read(limit, &layer) == rasm_rhino_status_missing);
    CHECK(std::bit_cast<ON_UUID>(layer) == ON_nil_uuid);
    CHECK(rasm_rhino_dimension_layer_set(limit, product) == rasm_rhino_status_missing);
    bool received = false;
    CHECK(rasm_rhino_overrides_read(limit, &product, 1U, {.context = &received, .receive = [](void* context, const void*, std::size_t) { *static_cast<bool*>(context) = true; }})
          == rasm_rhino_status_missing);
    CHECK_FALSE(received);
    ON_Point geometry{ON_3dPoint::Origin};
    ON_Write3dmBufferArchive archive{0U, 0U, ON_BinaryArchive::CurrentArchiveVersion(), ON_BinaryArchive::ArchiveOpenNURBSVersionToWrite(static_cast<unsigned int>(ON_BinaryArchive::CurrentArchiveVersion()), ON::Version())};
    REQUIRE(archive.WriteObject(geometry));
    const rasm_rhino_archive staged{
        .data = static_cast<const std::uint8_t*>(archive.Buffer()), .count = archive.SizeOfArchive(), .version = archive.Archive3dmVersion(), .opennurbs = archive.ArchiveOpenNURBSVersion()
    };
    CHECK(rasm_rhino_default_override_remove(staged, {.context = &received, .receive = [](void* context, const void*, std::size_t) { *static_cast<bool*>(context) = true; }})
          == rasm_rhino_status_mismatched);
    CHECK_FALSE(received);
}
