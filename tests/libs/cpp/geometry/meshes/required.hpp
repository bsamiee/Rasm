#pragma once

#include <catch2/catch_test_macros.hpp>

#include <cstdint>
#include <expected>
#include <utility>

#include "geometry/meshes/scene.h"
#include "graphics/shading/primitives.h"
#include "meshes/solids.hpp"
#include "testing/string_makers.hpp"

namespace test::meshes {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Held>
auto required(std::expected<Held, mesh_status> made) -> Held {
    REQUIRE(made.error_or(mesh_status_done) == mesh_status_done);
    return *std::move(made);
}

inline auto site_near(const mesh_scene& scene, packed_float3 point, std::uint32_t body = 0U) -> mesh_site {
    mesh_site found{};
    REQUIRE(mesh_sites_find(&scene, &point, 1UZ, body, none, 10.0F, nullptr, nullptr, &found, nullptr) == mesh_status_done);
    REQUIRE(found.body == body);
    return found;
}

}
