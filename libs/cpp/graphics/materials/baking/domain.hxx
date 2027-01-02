#pragma once

// IWYU pragma: begin_exports
#include <algorithm>
#include <compare>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <map>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "data/parameters/vectors.h"
#include "graphics/imaging/relief/domain.h"
#include "graphics/imaging/relief/erosion.h"
#include "graphics/imaging/relief/heights.h"
#include "graphics/imaging/relief/regions.h"
#include "graphics/imaging/relief/sky_view.h"
#include "graphics/materials/bake.h"
#include "graphics/materials/texel.h"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/objects.hxx"
#include "graphics/scheduling/queue.hxx"
#include "graphics/scheduling/transients.hxx"
#include "graphics/shading/kernel.h"
#include "graphics/shading/textures.h"

#include "region.h"
// IWYU pragma: end_exports

#pragma clang assume_nonnull begin

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

struct Library;
struct Recorder;

// --- [WINDOWS]

struct Texels {
    std::int64_t x{};
    std::int64_t y{};

    constexpr auto operator[](int axis) const -> std::int64_t { return axis == 0 ? x : y; }

    constexpr auto longest() const -> std::int64_t { return std::max(x, y); }

    auto grid() const -> MTLSize { return {.width = static_cast<std::size_t>(x), .height = static_cast<std::size_t>(y), .depth = 1U}; }

    constexpr auto operator==(const Texels&) const -> bool = default;

    friend constexpr auto operator+(Texels left, Texels right) -> Texels { return {.x = left.x + right.x, .y = left.y + right.y}; }

    friend constexpr auto operator-(Texels left, Texels right) -> Texels { return {.x = left.x - right.x, .y = left.y - right.y}; }

    friend constexpr auto operator*(Texels size, std::int64_t scale) -> Texels { return {.x = size.x * scale, .y = size.y * scale}; }

    friend constexpr auto operator/(Texels size, std::int64_t scale) -> Texels { return {.x = size.x / scale, .y = size.y / scale}; }
};

struct Window {
    Texels first{};
    Texels size{};

    auto operator==(const Window&) const -> bool = default;

    auto end() const -> Texels { return first + size; }

    auto texels() const -> double { return static_cast<double>(size.x) * static_cast<double>(size.y); }

    auto spans(int axis, Texels extent) const -> bool { return first[axis] == 0 && size[axis] == extent[axis]; }

    auto joined(const Window& other) const -> Window {
        const Texels start{.x = std::min(first.x, other.first.x), .y = std::min(first.y, other.first.y)};
        const Texels stop{.x = std::max(end().x, other.end().x), .y = std::max(end().y, other.end().y)};
        return {.first = start, .size = stop - start};
    }
};

struct Point_list {
    std::vector<scheduling::Argument> arguments MEANING("Points, and the relief prepared around them, for the kernels that ask where a texel lies");
    std::uint32_t closing MEANING("Bit of each axis whose cut the points lie beside");
};

struct Tile {
    shading_kernel_origin first{};
    std::uint32_t width{};
    std::uint32_t height{};
    Texels lattice{.x = first.x, .y = first.y};
    std::shared_ptr<const Point_list> points MEANING("Where its texels lie, null where they lie side by side on the domain"){};
    bool bare MEANING("Searches a seam before its relief has been measured"){};

    auto placed(scheduling::Pass pass) const -> scheduling::Pass;
};

// --- [DOMAIN]

struct Held_bytes {
    double kept{};
    double working{};

    auto beside(Held_bytes other) const -> Held_bytes { return {.kept = kept + other.kept, .working = std::max(working, other.working)}; }
};

struct Host_object {
    std::uint32_t object{};
    std::uint32_t instance{};
    std::uint32_t face{};

    auto operator<=>(const Host_object&) const = default;
};

struct Domain {
    material_domain bounds{};
    Host_object owner{};
    bool spatial{bounds.positions != nullptr};
    imaging_relief_domain relief{.texel_size = bounds.placement.texel, .across = bounds.across, .down = bounds.down};
    Texels extent{.x = bounds.width, .y = bounds.height};
    id<MTLBuffer> _Nullable continuations{};

    auto hold(scheduling::Storing& storing) -> void;

    auto covers_all() const -> bool { return bounds.positions == nullptr && bounds.slots == nullptr; }

    auto continued() const -> std::uint32_t { return static_cast<std::uint32_t>(bounds.continuation_count); }

    MEANING("Its mesh for a plan of imaging, by the roles that plan names") auto mesh(std::uint32_t positions, std::uint32_t charts, std::uint32_t onward) const
        -> std::map<std::uint32_t, id<MTLResource> _Nullable>;

    auto all() const -> Window { return {.size = extent}; }

    auto size() const -> simd_float2 { return simd_float2{static_cast<float>(extent.x), static_cast<float>(extent.y)} * relief.texel_size; }

    auto finest_pitch() const -> float { return std::min(relief.texel_size.x, relief.texel_size.y); }

    auto at_pitch(float pitch) const -> Domain;

    auto over(const Window& window) const -> imaging_relief_domain;

    MEANING("Texels of a map over one window that lie in another") auto inside(const Window& over, const Window& need) const -> shading_sample_region;

    auto region(const Tile& tile, std::uint32_t stride, shading_kernel_origin continued = {}) const -> material_region;
};

// --- [START]

struct Environment {
    explicit Environment(const material_environment& stated);

    id<MTLTexture> _Nullable raised{};
    id<MTLBuffer> _Nullable outlines{};
    id<MTLBuffer> _Nullable units{};
    std::vector<material_supply> supplies;
    std::vector<material_supply_row> channels{};
    std::optional<material_outline> outline;
    float finest;
    float reach;
    std::optional<std::uint32_t> cycles;
    std::optional<imaging_relief_sky_view> exposure;
    std::optional<material_grouping> grouping;
    std::optional<material_wash> wash;
    std::optional<imaging_relief_erosion> weathering;
    bool borrows MEANING("Looks at a surface for a bake or a sampler, which has the heights found from normals and hands them over in raised"){};
    bool restates{};

    auto supplied(material_property property) const -> id<MTLTexture> _Nullable;

    auto finishes(material_property property) const -> bool;

    auto normals() const -> id<MTLTexture> _Nullable { return !borrows && supplied(material_property_height) == nil ? supplied(material_property_geometry_normal) : nil; }

    auto maps() const {
        return supplies | std::views::transform([](const material_supply& supply) static { return id<MTLTexture>{supply.texture}; });
    }

    auto supply(scheduling::Pass pass, id<MTLTexture> _Nullable relief) const -> scheduling::Pass;

    auto hold(scheduling::Storing& storing) -> void;
};

struct Placement_maps {
    id<MTLTexture> _Nullable relief{};
    id<MTLTexture> _Nullable distances{};
    id<MTLTexture> _Nullable units{};
    id<MTLBuffer> _Nullable rows{};
    id<MTLBuffer> _Nullable regions MEANING("Regions of a mask on a mesh, by the entries of units"){};
    id<MTLBuffer> _Nullable stock{};
    id<MTLBuffer> _Nullable outlines{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WINDOWS]

auto floor_of(std::int64_t value, std::int64_t step) -> std::int64_t;

auto tiles_in(const Window& window, Texels extent, std::int64_t step) -> std::vector<Tile>;

inline auto parts_of(Window window, Texels side) {
    const auto across = (window.size.x + side.x - 1) / side.x;
    const auto down = (window.size.y + side.y - 1) / side.y;
    return std::views::indices(across * down) | std::views::transform([=](std::int64_t index) {
        const Texels offset{.x = index % across * side.x, .y = index / across * side.y};
        const auto left = window.size - offset;
        return Window{.first = window.first + offset, .size = {.x = std::min(side.x, left.x), .y = std::min(side.y, left.y)}};
    });
}

// --- [START]

auto lanes_of(std::span<const material_lane> lanes, std::uint32_t count, std::uint32_t whole) -> std::vector<material_lane>;

auto lanes_of(const material_supply& supply) -> std::vector<material_lane>;

auto states_lane(const Library& library, const material_lane& lane) -> bool;

auto states_supply(const Library& library, std::size_t index, const material_supply& supply) -> std::expected<void, scheduling::Failure>;

auto place(Recorder& recorder, const Domain& domain, const Environment& environment) -> Placement_maps;

auto placement_bytes(const Domain& domain, const Environment& environment) -> Held_bytes;

// --- [REGIONS]

auto region_search(const Domain& domain, imaging_region_rule rule) -> imaging_region_search;

}

#pragma clang assume_nonnull end
