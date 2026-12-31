#pragma once

#include <expected>
#include <vector>

#include "atlas.h"
#include "scene.h"

namespace geometry::meshes {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto continuations(const mesh_atlas& atlas) noexcept -> std::expected<std::vector<mesh_continuation>, mesh_status>;

}
