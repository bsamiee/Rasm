#pragma once

#include <expected>
#include <filesystem>
#include <map>
#include <optional>
#include <string>
#include <vector>

#include "materials/appearance.hpp"

namespace test::appearance {

// --- [TYPES] ---------------------------------------------------------------------------

struct Photographed {
    std::vector<Window> windows;
    float metric;
};

struct Pairing {
    std::string look;
    std::optional<std::string> shine;
};

struct Reference_library {
    std::map<std::string, Appearance> surfaces;
    std::map<std::string, Pairing> pairings;

    auto reference(const std::string& preset) const -> std::optional<Appearance>;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto photographed(const std::filesystem::path& folder) -> std::expected<Photographed, std::string>;

auto read_references(const std::filesystem::path& file) -> std::expected<Reference_library, std::string>;

auto write_references(const std::filesystem::path& file, const Reference_library& references) -> std::expected<void, std::string>;

}
