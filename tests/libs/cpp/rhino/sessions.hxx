#pragma once

#include <utility>

#include <catch2/catch_test_macros.hpp>

#include "rhino/errors.h"
#include "rhino/identities.h"
#include "rhino_host/library_session.hxx"

namespace test {

// --- [FIXTURES] ------------------------------------------------------------------------

inline auto session(rhino_uuid product = new_uuid()) {
    auto opened = open_session(product);
    CAPTURE(opened.error_or(rhino_status_done));
    REQUIRE(opened.has_value());
    return *std::move(opened);
}

inline auto register_list(const decltype(session())& owner) -> Display_list_registration {
    auto added = Display_list_registration::add(owner);
    CAPTURE(added.error_or(rhino_status_done));
    REQUIRE(added.has_value());
    return *std::move(added);
}

}
