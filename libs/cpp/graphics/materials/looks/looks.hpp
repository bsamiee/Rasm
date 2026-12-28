#pragma once

#include <filesystem>
#include <string>
#include <string_view>
#include <vector>

#include "graphics/materials/library.h"

namespace graphics::materials {

// --- [STEP] ----------------------------------------------------------------------------

auto write_looks(const material_library& library, const std::filesystem::path& folder, std::string_view shaders) -> std::vector<std::string>;

}
