#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <array>
#include <cstdint>
#include <limits>
#include <memory>
#include <ranges>
#include <thread>
#include <tuple>
#include <utility>

#include "rhino/interactive/lists.h"
#include "rhino/session/display.h"
#include "rhino/session/library.h"
#include "rhino/session/session.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/records.h"
#include "rhino/viewport/drawings.h"

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr rasm_rhino_uuid product{.data1 = 0x395173BEU, .data2 = 0xE221U, .data3 = 0x45F3U, .data4 = {0x85U, 0x31U, 0x2AU, 0x0BU, 0x68U, 0xC9U, 0xD1U, 0x04U}};
constexpr std::uint32_t limit = std::numeric_limits<std::uint32_t>::max();

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Interface verification refuses an incompatible digest", "[abi][rhino]") {
    ON::Begin();
    CHECK(rasm_rhino_interface_verify(RASM_RHINO_INTERFACE_DIGEST ^ 1ULL) == rasm_rhino_status_unsupported);
}

TEST_CASE("Session handshake refuses a nil product identity", "[abi][rhino][host]") {
    ON::Begin();
    rasm_rhino_session previous;
    rasm_rhino_session* session = &previous;
    CHECK(rasm_rhino_open({}, &session) == rasm_rhino_status_invalid);
    CHECK(session == nullptr);
}

TEST_CASE("Closing an owned session releases each accepted display registration once", "[abi][rhino][host]") {
    ON::Begin();
    std::array releases{0U, 0U};
    rasm_rhino_session* opened = nullptr;
    REQUIRE(rasm_rhino_open(product, &opened) == rasm_rhino_status_done);
    std::unique_ptr<rasm_rhino_session, decltype([](rasm_rhino_session* session) { rasm_rhino_close(session); })> owner{opened};
    REQUIRE(owner != nullptr);
    rasm_rhino_display_list spec{};
    spec.scale = 1.0;
    std::array<rasm_rhino_handle, std::tuple_size_v<decltype(releases)>> handles{};
    std::ranges::for_each(std::views::zip(releases, handles), [&](auto entry) {
        auto [calls, handle] = entry;
        const rasm_rhino_display_callbacks callbacks{
            .on = [](void*, const rasm_rhino_display_event*) { return rasm_rhino_status_done; }, .released = [](void* context) { ++*static_cast<unsigned*>(context); }, .context = &calls
        };
        REQUIRE(rasm_rhino_display_list_add(opened, &spec, callbacks, &handle) == rasm_rhino_status_done);
    });
    CHECK(handles[0] != handles[1]);
    CHECK(releases == std::array{0U, 0U});
    REQUIRE(rasm_rhino_release(opened, handles[0]) == rasm_rhino_status_done);
    CHECK(releases == std::array{1U, 0U});
    owner.reset();
    CHECK(releases == std::array{1U, 1U});
}

TEST_CASE("Release refuses foreign pool and unseen handles without consuming a different resource", "[abi][rhino][host]") {
    ON::Begin();
    rasm_rhino_session* raw = nullptr;
    REQUIRE(rasm_rhino_open(product, &raw) == rasm_rhino_status_done);
    const std::unique_ptr<rasm_rhino_session, decltype([](rasm_rhino_session* session) { rasm_rhino_close(session); })> owned{raw};
    REQUIRE(owned != nullptr);
    std::array<std::uint8_t, 4> texel{};
    const rasm_rhino_drawing drawing{
        .kind = rasm_rhino_drawing_kind_bitmap,
        .reserved = 0U,
        .data = {
            .bitmap = {
                .data = texel.data(),
                .length = texel.size(),
                .stride = texel.size(),
                .region = {.x = 0, .y = 0, .width = 1, .height = 1},
                .format = std::to_underlying(CRhinoDisplayEngine::PixelFormat::BGRA8),
                .pixel_size = static_cast<std::uint32_t>(texel.size()),
                .bottom_up = false,
                .reserved = {}
            }
        }
    };
    rasm_rhino_handle handle{};
    REQUIRE(rasm_rhino_drawing_add(owned.get(), &drawing, &handle) == rasm_rhino_status_done);
    rasm_rhino_session* second = nullptr;
    REQUIRE(rasm_rhino_open(product, &second) == rasm_rhino_status_done);
    const std::unique_ptr<rasm_rhino_session, decltype([](rasm_rhino_session* session) { rasm_rhino_close(session); })> other{second};
    rasm_rhino_handle foreign{};
    REQUIRE(rasm_rhino_drawing_add(other.get(), &drawing, &foreign) == rasm_rhino_status_done);
    CHECK(rasm_rhino_release(owned.get(), foreign) == rasm_rhino_status_mismatched);
    CHECK(rasm_rhino_release(other.get(), foreign) == rasm_rhino_status_done);
    auto forged = handle;
    forged.pool = limit;
    CHECK(rasm_rhino_release(raw, forged) == rasm_rhino_status_mismatched);
    forged = handle;
    forged.generation += 1U;
    CHECK(rasm_rhino_release(raw, forged) == rasm_rhino_status_missing);
    CHECK(rasm_rhino_release(raw, handle) == rasm_rhino_status_done);
    CHECK(rasm_rhino_release(raw, handle) == rasm_rhino_status_missing);
}

TEST_CASE("Worker threads cannot acquire a session", "[abi][rhino]") {
    ON::Begin();
    rasm_rhino_session previous;
    rasm_rhino_session* session = &previous;
    rasm_rhino_status status = rasm_rhino_status_done;
    std::jthread([&] { status = rasm_rhino_open(product, &session); }).join();
    CHECK(status == rasm_rhino_status_declined);
    CHECK(session == nullptr);
}
