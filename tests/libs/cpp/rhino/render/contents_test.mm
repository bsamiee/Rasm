#include <RhRdkBasicMaterial.h>
#include <boost/scope/scope_exit.hpp>
#include <catch2/catch_test_macros.hpp>

#include <array>
#include <utility>

#include "rhino/events/events.h"
#include "rhino/library_session.hpp"
#include "rhino/render/contents.h"
#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/identities.h"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Content registries and edits reject workers before accessing RDK state", "[rhino][render]") {
    ON::Begin();
    const rhino_content_data_key key{};
    CHECK(test::worker_then_caller(rhino_content_data_register, key) == std::array{rhino_status_declined, rhino_status_invalid});
    bool registered = true;
    CHECK(test::off_main_thread(rhino_content_serializer_read, rhino_text{}, &registered) == rhino_status_declined);
    CHECK_FALSE(registered);
    CHECK(rhino_content_serializer_read({}, &registered) == rhino_status_invalid);

    CRhRdkBasicMaterial material;
    REQUIRE(material.Initialize());
    const auto cleanup = boost::scope::make_scope_exit([&material] { material.Uninitialize(); });
    CRhRdkContent* const content = &material;
    unsigned deliveries{};
    const auto rows = test::counting_rows(deliveries);
    CHECK(test::worker_then_caller(rhino_content_data_read, content, key, rows) == std::array{rhino_status_declined, rhino_status_invalid});
    CHECK(test::worker_then_caller(rhino_content_data_write, content, key, nullptr, 0UZ) == std::array{rhino_status_declined, rhino_status_invalid});
    const rhino_content_data_key absent{.plugin = test::new_uuid(), .key = test::new_uuid()};
    CHECK(test::worker_then_caller(rhino_content_data_read, content, absent, rows) == std::array{rhino_status_declined, rhino_status_missing});
    CHECK(deliveries == 0U);
    CHECK(rhino_content_serializer_read(test::nul_split_text(3UZ), &registered) == rhino_status_invalid);
}

TEST_CASE("Content selection and texture baking refuse workers before resolving document objects", "[rhino][render]") {
    ON::Begin();
    unsigned deliveries{};
    const auto rows = test::counting_rows(deliveries);
    SECTION("Selection") {
        CHECK(test::worker_then_caller(rhino_content_selection_read, 0U, rhino_content_kind_material, rows) == std::array{rhino_status_declined, rhino_status_missing});
        CHECK(test::worker_then_caller(rhino_content_selection_set, 0U, rhino_content_kind_material, nullptr, 0UZ) == std::array{rhino_status_declined, rhino_status_missing});
    }

    SECTION("Baking") {
        rhino_bake_request request{};
        request.channel = std::to_underlying(ON_Texture::TYPE::diffuse_texture);
        request.width = request.height = 1;
        rhino_bake_need need{.needed = true, .double_sided = true};
        auto state = rhino_bake_state_submitted;
        CHECK(test::off_main_thread(rhino_texture_bake_need_read, &request.surface, 0U, rhino_uuid{}, &need) == rhino_status_declined);
        CHECK_FALSE(need.needed);
        CHECK_FALSE(need.double_sided);
        CHECK(test::off_main_thread(rhino_texture_bake, &request, rows, &state) == rhino_status_declined);
        CHECK(state == rhino_bake_state{});
        CHECK(rhino_texture_bake_need_read(&request.surface, 0U, {}, &need) == rhino_status_missing);
        CHECK(rhino_texture_bake(&request, rows, &state) == rhino_status_missing);
    }
    CHECK(deliveries == 0U);
}
