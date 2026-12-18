#include <catch2/catch_test_macros.hpp>

#include <cstddef>
#include <thread>

#include "rhino/document/files.h"
#include "rhino/headless_document.hpp"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(test::Headless_document, "The save in progress is read only on Rhino's main thread", "[rhino][document]") {
    REQUIRE(ready());
    const rhino_rows ignored{.context = nullptr, .receive = [](void*, const void*, std::size_t) static {}};
    rhino_status worker{};
    std::jthread{[&] { worker = rhino_document_write_read(ownership.get(), ignored); }}.join();
    CHECK(worker == rhino_status_declined);
    CHECK(rhino_document_write_read(ownership.get(), ignored) == rhino_status_missing);
}
