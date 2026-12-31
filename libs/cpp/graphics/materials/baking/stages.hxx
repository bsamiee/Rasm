#pragma once

// IWYU pragma: begin_exports
#include <array>
#include <cstddef>
#include <cstdint>
#include <map>
#include <memory>
#include <optional>
#include <span>
#include <vector>

#include "graphics/materials/library.hxx"
#include "graphics/scheduling/objects.hxx"
#include "graphics/scheduling/queue.hxx"

#include "domain.hxx"
#include "evaluations.hxx"
#include "formings.hxx"
#include "steps.hxx"
#include "surveys.hxx"
// IWYU pragma: end_exports

#pragma clang assume_nonnull begin

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

struct Kept_tile {
    std::map<std::size_t, id<MTLBuffer>> states{};
    std::array<id<MTLBuffer> _Nullable, 3U> history{};
};

struct Surface_cut {
    std::size_t steps{};
    std::map<std::array<std::uint32_t, 6U>, Kept_tile> tiles{};
};

struct Cut_place {
    Window source{};
    std::uint32_t reduction{1U};
    bool identifying{};
    std::vector<std::array<std::uint32_t, 5U>> tiles{};

    static auto part(const Tile& tile, std::uint32_t copies) { return std::array{tile.first.x, tile.first.y, tile.width, tile.height, copies}; }

    auto operator==(const Cut_place&) const -> bool = default;
};

struct Stages {
    struct Scratch {
        std::vector<std::array<id<MTLBuffer> _Nullable, 4U>> states{};
        decltype(Kept_tile::history) history{};
        id<MTLBuffer> _Nullable worn{};
        id<MTLBuffer> _Nullable reached{};
        id<MTLBuffer> _Nullable exposure{};
        id<MTLBuffer> _Nullable points{};
        id<MTLBuffer> _Nullable partials{};
    };

    struct Pending_tile {
        std::size_t steps;
        decltype(Surface_cut::tiles)::key_type key;
    };

    Stages(Recorder& into [[clang::lifetimebound]], const Domain& over [[clang::lifetimebound]], const Environment& around [[clang::lifetimebound]], const Surveys& measured [[clang::lifetimebound]])
        : recorder{into}, domain{over}, environment{around}, surveys{measured} {}

    Stages(const Stages&) = delete;

    Recorder& recorder;
    const Domain& domain;
    const Environment& environment;
    const Surveys& surveys;
    Evaluations evaluations{recorder, domain};
    std::shared_ptr<const Program> program{};
    std::optional<Placement_maps> placement{};
    std::uint32_t side{};
    std::uint32_t parts MEANING("Times smaller a tile beside a cut is, whose surface is formed four times"){1U};
    bool bare MEANING("Forms it for the search of a cut, which reads nothing measured of its relief"){};
    bool identifying{};
    bool sampled{};

    // --- [PLANS]

    std::vector<Stage_inputs> inputs{};
    std::vector<Forming_plan> plans MEANING("How each surface of the program is formed, the finished one last"){};
    std::vector<id<MTLBuffer> _Nullable> reading_rows{};
    std::vector<std::uint64_t> workloads{};
    std::vector<std::uint64_t> field_workloads{};
    std::vector<float> sunken MEANING("Depth every texel of a stage is known to lose, 0 where they differ"){};

    // --- [STORAGE]

    Scratch scratch{};
    std::array<std::size_t, 3U> history_sizes{};
    std::size_t worn_rows{};
    std::vector<Surface_cut> cuts MEANING("Steps after which tiles are kept, the fewest first"){};
    Cut_place cut_place MEANING("What those tiles are of, by the tiles it is formed in"){};
    std::vector<Pending_tile> unsettled MEANING("Tiles kept by passes the GPU has not ended"){};
    std::span<const Surface_cut> borrowed{};
    std::size_t shared_steps{};

    // --- [OPENING]

    auto open(std::shared_ptr<const Program> stated, std::size_t unchanged) -> void;

    auto resize(std::uint32_t across) -> void;

    auto forget() -> void;

    // --- [TILES]

    auto tile_texels() const -> std::size_t { return std::size_t{side} * side; }

    auto tile_bytes() const -> std::size_t;

    MEANING("Side of the largest tile that takes no more than these bytes, a multiple of reduction") auto fitting_side(double bytes, std::uint32_t reduction) const -> std::uint32_t;

    auto scratch_buffer(auto& held, std::size_t size) -> id<MTLBuffer> _Nullable { return size == 0U ? nil : held.length >= size ? held : (held = recorder.storing().room<std::byte>(size)); }

    MEANING("One surface of the program over a tile, or over the same tile a repeat further on") auto form(const Tile& tile, shading_kernel_origin continued, std::optional<std::size_t> surface)
        -> id<MTLBuffer> _Nullable;

    MEANING("Passes that form a surface over a window, to be priced and not run") auto passes_over(const Window& window, std::size_t count) -> std::vector<scheduling::Step>;

    // --- [KEPT_SURFACES]

    MEANING("Keeps each repeat of the tiles of a source after as many steps as the room takes") auto keep(Cut_place place, double room) -> void;

    MEANING("Lets go of the tiles that hold a surface of the program or any that follows it") auto drop(std::size_t surface) -> void;

    auto keep_before(std::size_t unchanged, std::span<const Forming_step> earlier = {}) -> void;

    auto finish_keeping() -> void;

    auto settle() -> void { unsettled.clear(); }

    auto revert() -> void;

    MEANING("Goes on from what another program kept of the stages both share") auto follow(const Stages& first, std::size_t unchanged) -> void;

    auto sheltered(std::size_t surface) const -> bool;

    // --- [EVEN_DEPTHS]

    auto samples() const -> bool;

    auto sample() -> void;

private:
    struct Tile_run;

    auto supplied(scheduling::Pass pass) const -> scheduling::Pass;
    auto region_within(const Tile& tile, shading_kernel_origin continued, const Relief_survey& survey) const -> material_region;
    auto most(std::size_t Forming_plan::* part) const -> std::size_t;
    auto history_bytes(std::size_t depths, std::size_t losses, std::size_t places) const -> std::array<std::size_t, 3U>;
    auto holds(const Kept_tile& kept, std::size_t begun) const -> bool;
    auto shorten(std::size_t steps) -> void;
    auto inherit(std::span<const float> depths, std::size_t unchanged) -> bool;
};

}

#pragma clang assume_nonnull end
