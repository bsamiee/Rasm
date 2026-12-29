#pragma once

#include <compare>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <optional>
#include <span>
#include <string>
#include <string_view>
#include <vector>

#include "catalog.hxx"
#include "data/parameters/parameter.h"
#include "design.h"
#include "graphics/scheduling/errors.hxx"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/lowering.h"

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

struct Surface_reads {
    std::uint32_t reader{};
    std::uint32_t formed MEANING("First that reads what was formed on a surface, which a bare one cannot answer"){};
    std::uint32_t uneven{};
    bool following{};
    std::vector<std::uint32_t> named{};
    std::vector<std::uint32_t> measured{};
    std::vector<std::uint32_t> once MEANING("Those of measured that some number of a whole piece takes"){};
};

struct Field_evaluation {
    std::uint32_t before{};
    field_reach reach{};
    std::vector<std::uint32_t> surfaces{};
    std::vector<std::uint32_t> results{};
    std::vector<std::uint32_t> measured{};
    std::vector<std::uint32_t> once{};

    auto samples(std::size_t texels) const -> std::size_t { return reach == field_reach_surface ? 1UZ : texels; }
};

struct Field_samples {
    std::uint64_t address{};
    std::size_t stride{};
    std::uint32_t each{};
};

struct Followed_result {
    std::size_t evaluation{};
    std::size_t result{};
    std::uint32_t field{};
    field_lane lane{};

    auto operator==(const Followed_result&) const -> bool = default;
};

struct Followed_stage {
    std::vector<field_control> settled{};
    std::vector<field_control> controls{};
    std::vector<Followed_result> followed{};
};

struct Field_share {
    std::uint32_t field{};
    field_measure measure{};

    auto operator<=>(const Field_share&) const -> std::strong_ordering = default;
};

struct Field_plan {
    std::vector<Field_evaluation> evaluations{};
    std::vector<Followed_stage> stages{};
    std::vector<Field_share> shares{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto field_nodes(std::span<const material_node> fields) -> std::vector<field_node>;

auto reads_picture(std::string_view stage, std::span<const std::byte> record) -> bool;

auto reads_of(std::span<const Node> fields, std::uint32_t number) -> Surface_reads;

auto varies(std::span<const Node> fields, std::uint32_t number) -> bool;

auto graph_of(std::span<const field_node> fields, std::span<const field_measurement> measurements = {}) -> field_graph;

auto lowered(field_graph asked, std::span<const field_control> controls, std::span<const std::uint32_t> results, std::optional<const field_storage&> storage = std::nullopt) -> field_lowered;

auto varies(std::span<const field_node> fields, const field_control& control) -> bool;

auto plan_fields(std::span<const field_node> fields, std::span<const material_node> stages) -> std::expected<Field_plan, field_lowered>;

auto guides_in(const Definition& definition, const Record_bytes& record) -> std::vector<Address>;

auto field_failure(std::span<const Node> fields, const field_lowered& answer) -> scheduling::Failure;

auto lowerable(const Catalog& catalog, std::span<const Node> stages, std::span<const Node> fields) -> std::expected<void, scheduling::Failure>;

auto settled(std::span<const Node> fields, const field_control& control, std::span<std::byte> row) -> std::expected<void, scheduling::Failure>;

auto settled(std::span<const field_node> fields, std::span<const field_control> controls, Record_bytes record) -> std::expected<Record_bytes, scheduling::Failure>;

auto with_made_lists(const Definition& definition, Record_bytes record, const std::string& place) -> std::expected<Record_bytes, scheduling::Failure>;

auto followed_record(const Followed_stage& stage, std::span<const Field_samples> samples, std::span<const field_measurement> measurements) -> Record_bytes;

}
