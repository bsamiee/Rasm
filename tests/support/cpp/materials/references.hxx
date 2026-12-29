#pragma once

#include <expected>
#include <filesystem>
#include <map>
#include <optional>
#include <string>
#include <vector>

#include "appearance.hxx"

namespace test::appearance {

// --- [TYPES] ---------------------------------------------------------------------------

struct Pairing {
    std::string look;
    std::optional<std::string> shine;
};

struct Reference_file {
    std::map<std::string, std::vector<std::string>> pairings;
    std::map<std::string, std::vector<std::optional<float>>> surfaces;
};

struct Reference_library {
    std::map<std::string, Appearance> surfaces;
    std::map<std::string, Pairing> pairings;

    auto reference(const std::string& preset) const -> std::optional<Appearance>;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto read_references(const std::filesystem::path& file) -> std::expected<Reference_library, std::string>;

auto write_references(const std::filesystem::path& file, const Reference_library& references) -> std::expected<void, std::string>;

}
