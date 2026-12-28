#include <catch2/catch_test_macros.hpp>

#include <array>

#include "rhino/document/files.h"
#include "rhino_host/headless_document.hpp"
#include "rhino_host/library_session.hpp"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(test::Headless_document, "Closing a headless document retires only its runtime serial", test::Headless_document::tags) {
    REQUIRE(ready());
    const auto* const live = &*document();
    const auto retired = [&] {
        const test::Headless_document another;
        REQUIRE(another.ready());
        auto& isolated = *another.document();
        CHECK(&isolated != live);
        CHECK(another.serial() != serial());
        REQUIRE(isolated.AddPointObject(ON_3dPoint::Origin) != nullptr);
        return another.serial();
    }();
    CHECK(CRhinoDoc::FromRuntimeSerialNumber(retired) == nullptr);
    const auto still_live = document();
    REQUIRE(still_live.has_value());
    REQUIRE(&*still_live == live);
    REQUIRE(still_live->AddPointObject(ON_3dPoint{1.0, 0.0, 0.0}) != nullptr);
}

TEST_CASE_METHOD(test::Headless_document, "A headless fixture observes a native close and worker creation leaves the live document intact", test::Headless_document::tags) {
    REQUIRE(ready());
    const test::Headless_document closed;
    REQUIRE(closed.ready());
    REQUIRE(CRhinoDoc::CloseDocument(closed.serial()));
    CHECK_FALSE(closed.document());
    CHECK_FALSE(closed.ready());

    CHECK(test::off_main_thread([this] {
        const test::Headless_document on_worker;
        return on_worker.serial() == CRhinoDoc::NullRuntimeSerialNumber && !on_worker.document() && !on_worker.ready() && !document();
    }));
    CHECK(ready());
    CHECK(CRhinoDoc::FromRuntimeSerialNumber(serial()) == &*document());
}

TEST_CASE_METHOD(test::Headless_document, "The save in progress is read only on Rhino's main thread", test::Headless_document::tags) {
    REQUIRE(ready());
    unsigned deliveries{};
    CHECK(test::worker_then_caller(rhino_document_write_read, serial(), test::counting_rows(deliveries)) == std::array{rhino_status_declined, rhino_status_missing});
    CHECK(deliveries == 0U);
}

TEST_CASE("A terminated file target cannot silently select a prefix of the requested path", "[rhino][document]") {
    ON::Begin();
    const CRhinoFileWriteOptions options;
    const rhino_write_request request{
        .options = &options, .target = test::nul_split_text(3UZ), .stated = rhino_write_flags_none, .values = rhino_write_flags_none, .document = CRhinoDoc::NullRuntimeSerialNumber, .reserved = 0U
    };
    unsigned deliveries{};
    CHECK(rhino_document_file_write(&request, test::counting_rows(deliveries)) == rhino_status_invalid);
    CHECK(deliveries == 0U);
}
