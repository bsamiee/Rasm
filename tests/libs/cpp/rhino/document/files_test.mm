#include <catch2/catch_test_macros.hpp>

#include <array>
#include <cstddef>
#include <cstdint>

#include "rhino/document/files.h"
#include "rhino/headless_document.hpp"
#include "rhino/library_session.hpp"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(test::Headless_document, "Closing a headless document retires only its runtime serial", "[rhino][document]") {
    REQUIRE(ready());
    const auto retired = [&] {
        const test::Headless_document another;
        REQUIRE(another.ready());
        CHECK(another.document() != document());
        CHECK(another.serial() != serial());
        REQUIRE(another.document()->AddPointObject(ON_3dPoint::Origin) != nullptr);
        return another.serial();
    }();
    CHECK(CRhinoDoc::FromRuntimeSerialNumber(retired) == nullptr);
    CHECK(CRhinoDoc::FromRuntimeSerialNumber(serial()) == document());
    REQUIRE(document()->AddPointObject(ON_3dPoint{1.0, 0.0, 0.0}) != nullptr);
}

TEST_CASE_METHOD(test::Headless_document, "A headless fixture observes a native close and worker creation leaves the live document intact", "[rhino][document]") {
    REQUIRE(ready());
    const test::Headless_document closed;
    REQUIRE(closed.ready());
    REQUIRE(CRhinoDoc::CloseDocument(closed.serial()));
    CHECK(closed.document() == nullptr);
    CHECK_FALSE(closed.ready());

    CHECK(test::off_main_thread([this] {
        const test::Headless_document on_worker;
        return on_worker.serial() == CRhinoDoc::NullRuntimeSerialNumber && on_worker.document() == nullptr && !on_worker.ready() && document() == nullptr;
    }));
    CHECK(ready());
    CHECK(CRhinoDoc::FromRuntimeSerialNumber(serial()) == document());
}

TEST_CASE_METHOD(test::Headless_document, "The save in progress is read only on Rhino's main thread", "[rhino][document]") {
    REQUIRE(ready());
    unsigned deliveries{};
    const rhino_rows rows{.context = &deliveries, .receive = [](void* context, const void*, std::size_t) static { ++*static_cast<unsigned*>(context); }};
    CHECK(test::off_main_thread(rhino_document_write_read, serial(), rows) == rhino_status_declined);
    CHECK(rhino_document_write_read(serial(), rows) == rhino_status_missing);
    CHECK(deliveries == 0U);
}

TEST_CASE("A terminated file target cannot silently select a prefix of the requested path", "[rhino][document]") {
    ON::Begin();
    constexpr std::array<std::uint16_t, 3> units{u'a', 0U, u'b'};
    const CRhinoFileWriteOptions options;
    const rhino_write_request request{
        .options = &options,
        .target = {.units = units.data(), .count = units.size()},
        .stated = rhino_write_flags_none,
        .values = rhino_write_flags_none,
        .document = CRhinoDoc::NullRuntimeSerialNumber,
        .reserved = 0U
    };
    CHECK(rhino_document_file_write(&request, {.context = nullptr, .receive = [](void*, const void*, std::size_t) static {}}) == rhino_status_invalid);
}
