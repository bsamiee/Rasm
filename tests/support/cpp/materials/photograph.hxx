#pragma once

#include <expected>
#include <filesystem>
#include <string>
#include <vector>

#include "appearance.hxx"

namespace test::appearance {

// --- [TYPES] ---------------------------------------------------------------------------

struct Photographed {
    std::vector<Window> windows;
    float metric;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto photographed(const std::filesystem::path& folder) -> std::expected<Photographed, std::string>;

}
