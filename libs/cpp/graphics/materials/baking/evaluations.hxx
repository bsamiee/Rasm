#pragma once

// IWYU pragma: begin_exports
#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <map>
#include <memory>
#include <optional>
#include <span>
#include <vector>

#include "graphics/materials/following.hxx"
#include "graphics/materials/library.hxx"
#include "graphics/materials/slots.h"
#include "graphics/materials/stage.h"
#include "graphics/scheduling/objects.hxx"
#include "graphics/scheduling/queue.hxx"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/preparation.h"

#include "domain.hxx"
#include "region.h"
#include "steps.hxx"
// IWYU pragma: end_exports

#pragma clang assume_nonnull begin

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

struct Field_maps {
    id<MTLTexture> _Nullable relief{};
    id<MTLTexture> _Nullable pieces MEANING("Its means over the pieces of a surface"){};

    auto operator==(const Field_maps&) const -> bool = default;
};

struct Evaluations {
    static constexpr auto longest_plane = 2048.0F;

    Evaluations(Recorder& into [[clang::lifetimebound]], const Domain& over [[clang::lifetimebound]])
        : recorder_{into}, domain_{over} {}

    Evaluations(const Evaluations&) = delete;

    auto plan() const [[clang::lifetimebound]] -> const Field_plan& { return program_->following; }

    auto open(std::shared_ptr<const Program> stated, std::uint32_t across) -> void;

    auto prepared() const -> bool { return prepared_; }

    auto guided() const -> bool { return !guides_.empty(); }

    MEANING("Measures the shares fields are ranked by, then lowers each chain and prepares the guides") auto prepare() -> void;

    auto forget(bool release = false) -> void;

    auto resize(std::uint32_t across) -> void;

    auto supply(std::size_t evaluation, const std::map<std::uint32_t, Field_maps>& maps) -> void;

    auto texel_bytes() const -> std::size_t {
        const auto count = [](std::size_t held, const Field_evaluation& stated) static { return held + (stated.reach == field_reach_surface ? 0UZ : stated.results.size()); };
        return program_->library->layouts.sample * std::ranges::fold_left(plan().evaluations, 0UZ, count);
    }

    MEANING("Bytes of its guides, and of the planes it measures shares on") auto held_bytes() const -> Held_bytes;

    auto evaluating(const Tile& tile, const material_region& region, std::size_t evaluation, const std::function<id<MTLBuffer> _Nullable(std::size_t)>& state) const -> scheduling::Pass;

    auto needed(std::size_t stage) const [[clang::lifetimebound]] -> std::span<const std::size_t> { return stage < stages_.size() ? std::span{stages_[stage].needed} : std::span<const std::size_t>{}; }

    auto bind(scheduling::Pass& pass, std::size_t stage) const -> void;

    auto record(std::size_t stage) const -> std::span<const std::byte>;

private:
    struct Chain {
        std::uint32_t kinds{};
        std::vector<std::byte> bytes{};
        std::vector<id<MTLTexture>> pictures{};
    };

    struct Evaluation {
        std::uint32_t kinds{};
        std::map<std::uint32_t, Field_maps> maps{};
        id<MTLBuffer> _Nullable chain{};
        id<MTLBuffer> _Nullable samples{};
        std::vector<id<MTLAllocation>> textures{};
    };

    struct Stage {
        id<MTLBuffer> record;
        std::vector<std::size_t> needed;
        std::vector<id<MTLAllocation>> textures{};
        id<MTLBuffer> _Nullable following{};
        std::map<std::size_t, std::vector<std::size_t>> guides MEANING("Each guide and its byte offsets in the uploaded record, including lists"){};
    };

    struct Plane {
        field_grid grid;
        material_field_map map;
        id<MTLTexture> texture;
    };

    struct Guide {
        std::uint32_t kinds{};
        std::uint32_t field;
        field_lane lane;
        packed_float2 extent;
        std::optional<Plane> plane{};
        id<MTLBuffer> _Nullable source{};
        std::vector<id<MTLTexture>> pictures{};
    };

    auto measurements() const -> std::vector<field_measurement>;

    auto chained(std::span<const std::uint32_t> results, const std::map<std::uint32_t, Field_maps>& maps) const -> Chain;

    auto plane_over(std::optional<packed_float2> frame) -> std::expected<Plane, scheduling::Failure>;

    auto guide_for(const material_guide& stated) -> std::expected<std::size_t, scheduling::Failure>;

    auto prepare_guide(Guide& guide) -> void;

    auto keep_stage(const Node& node, const Followed_stage& followed) -> std::expected<void, scheduling::Failure>;

    auto draw(const Plane& plane, std::uint32_t field, field_lane lane) -> void;

    auto counted(std::size_t share) -> id<MTLBuffer>;

    auto lower(std::size_t evaluation, const Chain& made) -> void;

    auto follow() -> void;

    Recorder& recorder_;
    const Domain& domain_;
    std::shared_ptr<const Program> program_{};
    std::vector<Evaluation> evaluations_{};
    std::vector<Stage> stages_{};
    std::vector<Guide> guides_{};
    std::vector<std::unique_ptr<field_distribution>> shares_{};
    std::size_t texels_{};
    bool prepared_{};
};

}

#pragma clang assume_nonnull end
