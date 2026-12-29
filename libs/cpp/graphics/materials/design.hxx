#pragma once

#include <glaze/json/generic_fwd.hpp>

#include <cstddef>
#include <cstdint>
#include <expected>
#include <map>
#include <memory>
#include <mutex>
#include <span>
#include <string>
#include <vector>

#include "catalog.hxx"
#include "design.h"
#include "graphics/scheduling/errors.hxx"
#include "records.hxx"

#pragma clang assume_nonnull begin

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

struct Chain {
    std::map<std::string, Step> fields{};
    std::vector<Step> stages{};
};

struct Variant {
    glz::generic::object_t edits{};
    double approved{};

    auto is_approved() const -> bool { return approved > 0.0; }
};

struct Document {
    std::uint32_t seed{};
    std::map<std::string, std::vector<Step>> given{};
    std::vector<Step> formed{};
    std::vector<Step> weathered{};
    std::map<std::string, Step> fields{};
    std::map<std::string, Chain> chains{};
    std::map<std::string, Variant> variants{};
    std::string source{};
};

struct Built {
    std::vector<Node> nodes{};
    std::vector<Node> fields{};
    std::size_t formed{};
    std::uint32_t seed{};

    static auto of(const Graph& graph) -> Built { return {.nodes = graph.nodes, .fields = graph.fields, .formed = graph.graph.formed, .seed = graph.graph.seed}; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto bound(const material_design& design, const material_instance& instance) -> std::expected<Built, scheduling::Failure>;

auto textured(Built made, const material_instance& instance) -> Built;

auto composed(const Catalog& catalog, const Graph& graph, std::span<const material_node> given) -> std::expected<Built, scheduling::Failure>;

}

struct material_design {
    material_design(std::shared_ptr<const graphics::materials::Catalog> listed, std::shared_ptr<const void> compiler, graphics::materials::Document stated, graphics::materials::Built made);

    material_design(material_design&&) = delete;

    std::shared_ptr<const graphics::materials::Catalog> catalog;
    std::shared_ptr<const void> host;
    graphics::materials::Document document;
    std::vector<material_variant> variants;
    graphics::materials::Graph graph;
    mutable std::once_flag written{};
    mutable std::string text{};
};

#pragma clang assume_nonnull end
