#pragma once

#import <Metal/MTLBuffer.h>
#import <Metal/MTLTexture.h>
#import <Metal/MTLTypes.h>
#include <objc/objc.h>
#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <optional>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "graphics/imaging/relief/erosion.h"
#include "graphics/imaging/relief/measurement.h"
#include "graphics/materials/bake.h"
#include "graphics/scheduling/transients.hpp"
#include "region.h"

#pragma clang assume_nonnull begin

namespace graphics::materials {

struct Recorder;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [WINDOWS]

struct Texels {
    std::int64_t x{};
    std::int64_t y{};

    constexpr auto operator[](int axis) const -> std::int64_t { return axis == 0 ? x : y; }

    constexpr auto longest() const -> std::int64_t { return std::max(x, y); }

    constexpr auto operator==(const Texels&) const -> bool = default;

    friend constexpr auto operator+(Texels a, Texels b) -> Texels { return {.x = a.x + b.x, .y = a.y + b.y}; }

    friend constexpr auto operator-(Texels a, Texels b) -> Texels { return {.x = a.x - b.x, .y = a.y - b.y}; }

    friend constexpr auto operator*(Texels a, std::int64_t scale) -> Texels { return {.x = a.x * scale, .y = a.y * scale}; }

    friend constexpr auto operator/(Texels a, std::int64_t scale) -> Texels { return {.x = a.x / scale, .y = a.y / scale}; }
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

struct Tile {
    metal_grid_origin first;
    std::uint32_t width;
    std::uint32_t height;
    Texels lattice{.x = first.x, .y = first.y};
};

// --- [DOMAIN]

struct Interior {
    MTLSize origin;
    MTLSize grid;
};

struct Held_bytes {
    double kept{};
    double working{};

    auto beside(Held_bytes other) const -> Held_bytes { return {.kept = kept + other.kept, .working = std::max(working, other.working)}; }
};

struct Host_object {
    std::uint32_t object{};
    std::uint32_t instance{};
    std::uint32_t face{};

    auto operator==(const Host_object&) const -> bool = default;
};

struct Domain {
    material_domain bounds;
    float footprint{};
    Host_object owner{};
    Relief_domain relief{.texel_size = bounds.placement.texel, .across = bounds.across, .down = bounds.down};
    Texels extent{.x = bounds.width, .y = bounds.height};
    MTLSize raster{MTLSizeMake(bounds.width, bounds.height, 1U)};

    auto covers_all() const -> bool { return bounds.positions == nullptr && bounds.slots == nullptr; }

    auto all() const -> Window { return {.size = extent}; }

    auto texel() const -> float { return footprint > 0.0F ? footprint : bounds.placement.texel; }

    auto size() const -> simd_float2 { return simd_float2{static_cast<float>(extent.x), static_cast<float>(extent.y)} * relief.texel_size; }

    auto at_pitch(float pitch) const -> Domain;

    auto over(const Window& window) const -> Relief_domain;

    auto origin_of(const Window& window) const -> metal_grid_origin;

    auto interior(const Window& over, const Window& need) const -> Interior;

    auto region(const Tile& tile, std::uint32_t stride, metal_grid_origin continued = {}) const -> Material_region;
};

// --- [START]

struct Environment {
    explicit Environment(const material_environment& stated)
        : given{stated.given},
          relaxation{data::outcomes::borrowed(stated.passes.relaxation)},
          exposure{data::outcomes::borrowed(stated.passes.exposure)},
          weathering{data::outcomes::borrowed(stated.passes.weathering)},
          wash{data::outcomes::borrowed(stated.passes.wash)},
          grouping{data::outcomes::borrowed(stated.passes.grouping)},
          outline{data::outcomes::borrowed(stated.passes.outline)},
          finest{stated.passes.finest} {}

    material_given given;
    std::optional<Relief_relaxation> relaxation;
    std::optional<Relief_sky_view> exposure;
    std::optional<Relief_erosion> weathering;
    std::optional<material_wash> wash;
    std::optional<material_grouping> grouping;
    std::optional<material_outline> outline;
    float finest;
    id<MTLBuffer> _Nullable outlines{};
    id<MTLBuffer> _Nullable units{};

    auto samples() const -> std::array<id<MTLTexture> _Nullable, 10U>;

    auto hold(scheduling::Storing& storing) -> void;
};

struct Placement_maps {
    id<MTLTexture> _Nullable relief{};
    id<MTLTexture> _Nullable distances{};
    id<MTLTexture> _Nullable units{};
    id<MTLBuffer> _Nullable rows{};
    id<MTLBuffer> _Nullable stock{};
    id<MTLBuffer> _Nullable outlines{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WINDOWS]

auto floor_of(std::int64_t value, std::int64_t step) -> std::int64_t;

auto tiles_in(const Window& window, Texels extent, std::int64_t step) -> std::vector<Tile>;

auto parts_of(const Window& window, Texels side) -> std::vector<Window>;

// --- [START]

auto complete(const material_drawing& drawing) -> bool;

auto place(Recorder& recorder, const Environment& environment) -> Placement_maps;

auto placement_bytes(const Domain& domain, const Environment& environment) -> Held_bytes;

// --- [REGIONS]

auto region_search(const Domain& domain, Region_rule rule) -> imaging_region_search;

auto region_bytes() -> double;

}

#pragma clang assume_nonnull end
