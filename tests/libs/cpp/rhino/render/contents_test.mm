#include <array>
#include <cstdint>
#include <utility>
#include <vector>

#include <RhRdkBasicMaterial.h>
#include <RhRdkPlugIn.h>
#include <boost/scope/scope_exit.hpp>
#include <catch2/catch_test_macros.hpp>
#include <opennurbs.h>

#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "rhino/identities.h"
#include "rhino/render/contents.h"
#include "rhino/sessions.hxx"
#include "rhino_host/headless_document.hxx"
#include "rhino_host/library_session.hxx"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Without RDK content registration, serializer lookup and change holds publish nothing", "[rhino][render]") {
    REQUIRE_FALSE(RhRdkIsAvailable());
    const auto session = test::session();
    CHECK(rhino_content_data_register({.plugin = test::new_uuid(), .key = test::new_uuid()}) == rhino_status_declined);

    bool registered = true;
    CHECK(rhino_content_serializer_read(test::nul_split_text(1UZ), &registered) == rhino_status_declined);
    CHECK_FALSE(registered);

    auto hold = test::populated_handle;
    CHECK(rhino_content_hold_add(session.get(), 0, false, &hold) == rhino_status_declined);
    CHECK(hold == rhino_handle{});
}

TEST_CASE("Content registries and edits reject workers before accessing RDK state", "[rhino][render]") {
    const rhino_content_data_key key{};
    constexpr std::array invalid{rhino_status_declined, rhino_status_invalid};
    CHECK(test::worker_then_caller(rhino_content_data_register, key) == invalid);
    bool registered = true;
    CHECK(test::off_main_thread(rhino_content_serializer_read, rhino_text{}, &registered) == rhino_status_declined);
    CHECK_FALSE(registered);
    CHECK(rhino_content_serializer_read({}, &registered) == rhino_status_invalid);

    CRhRdkBasicMaterial material;
    CRhRdkContent* const content = &material;
    REQUIRE(content->Initialize());
    const auto cleanup = boost::scope::make_scope_exit([content] { content->Uninitialize(); });
    unsigned deliveries{};
    const auto rows = test::counting_rows(deliveries);
    CHECK(test::worker_then_caller(rhino_content_data_read, content, key, rows) == invalid);
    CHECK(test::worker_then_caller(rhino_content_data_write, content, key, nullptr, 0UZ) == invalid);
    const rhino_content_data_key absent{.plugin = test::new_uuid(), .key = test::new_uuid()};
    CHECK(test::worker_then_caller(rhino_content_data_read, content, absent, rows) == std::array{rhino_status_declined, rhino_status_missing});
    CHECK(deliveries == 0U);
    CHECK(rhino_content_serializer_read(test::nul_split_text(3UZ), &registered) == rhino_status_invalid);
}

TEST_CASE("Custom material data preserves embedded zeros and non-text bytes", "[rhino][render]") {
    CRhRdkBasicMaterial material;
    CRhRdkContent* const content = &material;
    REQUIRE(content->Initialize());
    const auto cleanup = boost::scope::make_scope_exit([content] { content->Uninitialize(); });
    const rhino_content_data_key key{.plugin = test::new_uuid(), .key = test::new_uuid()};
    const std::vector<std::uint8_t> bytes{0xFF, 0x00, 0x80, 0x01, 0x00};
    std::vector<std::uint8_t> received;
    REQUIRE(rhino_content_data_write(content, key, bytes.data(), bytes.size()) == rhino_status_done);
    REQUIRE(rhino_content_data_read(content, key, test::collecting_rows<std::uint8_t>(received)) == rhino_status_done);
    CHECK(received == bytes);
}

TEST_CASE("A simulated base material keeps the original face slots and cached document indices", "[rhino][render]") {
    ON_Material source;
    ON_Material target;
    const auto first = ON_CreateId();
    const auto second = ON_CreateId();
    source.m_material_channel.Append(ON_UuidIndex{first, 7});
    source.m_material_channel.Append(ON_UuidIndex{second, 2});
    target.m_material_channel.Append(ON_UuidIndex{ON_CreateId(), 1});
    REQUIRE(rhino_material_channels_copy(&source, &target) == rhino_status_done);
    REQUIRE(target.m_material_channel.Count() == 2);
    CHECK(target.m_material_channel[0].m_id == first);
    CHECK(target.m_material_channel[0].m_i == 7);
    CHECK(target.m_material_channel[1].m_id == second);
    CHECK(target.m_material_channel[1].m_i == 2);
}

TEST_CASE("Content selection and texture baking refuse workers before resolving document objects", "[rhino][render]") {
    unsigned deliveries{};
    const auto rows = test::counting_rows(deliveries);
    const auto document = CRhinoDoc::NullRuntimeSerialNumber;
    SECTION("Selection") {
        constexpr std::array missing{rhino_status_declined, rhino_status_missing};
        CHECK(test::worker_then_caller(rhino_content_selection_read, document, rhino_content_kind_material, rows) == missing);
        CHECK(test::worker_then_caller(rhino_content_selection_set, document, rhino_content_kind_material, nullptr, 0UZ) == missing);
    }

    SECTION("Baking") {
        const rhino_bake_request request{.channel = std::to_underlying(ON_Texture::TYPE::diffuse_texture), .width = 1, .height = 1};
        constexpr auto functions = std::to_underlying(eRhRdkBakingFunctions::kNone);
        rhino_bake_need need{.needed = true, .double_sided = true};
        auto state = rhino_bake_state_submitted;
        CHECK(test::off_main_thread(rhino_texture_bake_need_read, &request.surface, functions, rhino_uuid{}, &need) == rhino_status_declined);
        CHECK_FALSE(need.needed);
        CHECK_FALSE(need.double_sided);
        CHECK(test::off_main_thread(rhino_texture_bake, &request, rows, &state) == rhino_status_declined);
        CHECK(state == rhino_bake_state{});
        CHECK(rhino_texture_bake_need_read(&request.surface, functions, {}, &need) == rhino_status_missing);
        CHECK(rhino_texture_bake(&request, rows, &state) == rhino_status_missing);
    }
    CHECK(deliveries == 0U);
}

TEST_CASE_METHOD(test::Headless_document, "A headless document has no editor selection and its point needs no texture baking", test::Headless_document::tags) {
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
