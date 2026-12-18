#include <RhRdkBasicMaterial.h>
#include <boost/scope/scope_exit.hpp>
#include <catch2/catch_test_macros.hpp>

#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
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
    CHECK(test::off_main_thread(rhino_content_data_register, key) == rhino_status_declined);
    CHECK(rhino_content_data_register(key) == rhino_status_invalid);
    bool registered = true;
    CHECK(test::off_main_thread(rhino_content_serializer_read, rhino_text{}, &registered) == rhino_status_declined);
    CHECK_FALSE(registered);
    CHECK(rhino_content_serializer_read({}, &registered) == rhino_status_invalid);

    CRhRdkBasicMaterial material;
    REQUIRE(material.Initialize());
    const auto cleanup = boost::scope::make_scope_exit([&material] { material.Uninitialize(); });
    CRhRdkContent* const content = &material;
    bool received{};
    const rhino_rows rows{.context = &received, .receive = [](void* context, const void*, std::size_t) static { *static_cast<bool*>(context) = true; }};
    CHECK(test::off_main_thread(rhino_content_data_read, content, key, rows) == rhino_status_declined);
    CHECK(test::off_main_thread(rhino_content_data_write, content, key, nullptr, 0UZ) == rhino_status_declined);
    CHECK(rhino_content_data_read(content, key, rows) == rhino_status_invalid);
    CHECK(rhino_content_data_write(content, key, nullptr, 0U) == rhino_status_invalid);
    const rhino_content_data_key absent{.plugin = std::bit_cast<rhino_uuid>(ON_CreateId()), .key = std::bit_cast<rhino_uuid>(ON_CreateId())};
    CHECK(test::off_main_thread(rhino_content_data_read, content, absent, rows) == rhino_status_declined);
    CHECK(rhino_content_data_read(content, absent, rows) == rhino_status_missing);
    CHECK_FALSE(received);

    constexpr std::array<std::uint16_t, 3> units{'a', 0, 'b'};
    const rhino_text name{.units = units.data(), .count = 1U};
    const rhino_text truncated{.units = units.data(), .count = units.size()};
    const rhino_variant value{};
    CHECK(test::off_main_thread(rhino_content_requirement_write, content, name, truncated, &value, rhino_requirement_context_program) == rhino_status_declined);
    CHECK(rhino_content_requirement_write(content, name, truncated, &value, rhino_requirement_context_program) == rhino_status_invalid);
    CHECK(rhino_content_requirement_write(content, truncated, name, &value, rhino_requirement_context_program) == rhino_status_invalid);
    rhino_variant text{};
    text.kind = rhino_variant_kind_string;
    text.text = truncated;
    CHECK(rhino_content_requirement_write(content, name, name, &text, rhino_requirement_context_program) == rhino_status_invalid);
    CHECK(rhino_content_serializer_read(truncated, &registered) == rhino_status_invalid);
}

TEST_CASE("Content selection and texture baking refuse workers before resolving document objects", "[rhino][render]") {
    ON::Begin();
    bool received{};
    const rhino_rows rows{.context = &received, .receive = [](void* context, const void*, std::size_t) static { *static_cast<bool*>(context) = true; }};
    SECTION("Selection") {
        CHECK(test::off_main_thread(rhino_content_selection_read, 0U, rhino_content_kind_material, rows) == rhino_status_declined);
        CHECK(test::off_main_thread(rhino_content_selection_set, 0U, rhino_content_kind_material, nullptr, 0UZ) == rhino_status_declined);
        CHECK(rhino_content_selection_read(0U, rhino_content_kind_material, rows) == rhino_status_missing);
        CHECK(rhino_content_selection_set(0U, rhino_content_kind_material, nullptr, 0U) == rhino_status_missing);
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
    CHECK_FALSE(received);
}
