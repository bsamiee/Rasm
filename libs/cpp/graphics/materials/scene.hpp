#pragma once

#import <Metal/MTL4AccelerationStructure.h>
#import <Metal/MTLAccelerationStructure.h>
#import <Metal/MTLBuffer.h>
#import <Metal/MTLTexture.h>
#import <Metal/MTLTypes.h>
#include <objc/objc.h>
#include <simd/simd.h>

#include <algorithm>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <type_traits>
#include <utility>
#include <vector>

#include "library.hpp"
#include "paths.h"
#include "scene.h"

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

namespace graphics::materials {

struct Surrounding_maps {
    std::vector<std::byte> key;
    id<MTLTexture> _Nullable panorama;
    id<MTLTexture> radiance;
    id<MTLTexture> filtered;
};

struct Leveled_texture {
    id<MTLTexture> given;
    id<MTLTexture> ready;
};

struct Lighting {
    std::uint64_t identity;
    material_light_rig rig;
    std::vector<metal_light> stated;
    std::vector<metal_light> lights;
    std::vector<light_mask> stated_masks;
    std::vector<light_mask> masks;
    std::vector<lamp_emitter> emitters;
    std::vector<Leveled_texture> textures;
    std::vector<id<MTLAllocation>> reached;
    Surrounding_maps maps;
    metal_environment environment;
};

struct Baked_rows {
    material_texel texel;
    std::uint64_t row_mask;
    id<MTLTexture> _Nullable rows;
    packed_float2 extent;
};

struct Surface_rows {
    std::vector<std::byte> key;
    std::shared_ptr<const Program> program;
    std::vector<id<MTLTexture>> inputs;
    Baked_rows baked;

    auto varies(material_property property) const -> bool { return (baked.row_mask >> material_row(property) & 1U) != 0U; }

    auto scatters() const -> bool;
    auto is_pane() const -> bool;
    auto is_opaque() const -> bool;
};

struct Bake_place {
    std::uint32_t object;
    std::size_t ordinal;
    std::size_t slot;
    std::vector<std::byte> domain;

    auto operator==(const Bake_place&) const -> bool = default;
};

struct Held_bake {
    Bake_place place;
    std::shared_ptr<material_bake> bake;
};

struct Section {
    std::size_t surface{};
    std::uint64_t vertices{};
    std::uint64_t points{};
    std::uint64_t indices{};
    std::uint64_t objects{};
};

struct Form_key {
    std::vector<std::byte> shape;
    std::vector<std::byte> topology;
};

struct Form {
    Form_key key;
    std::vector<Section> sections;
    std::vector<id<MTLAllocation>> reached;
    id<MTLAccelerationStructure> structure;
    material_bounds bounds;
    std::uint32_t refits;
};

struct Placed_shape {
    std::vector<std::shared_ptr<const Surface_rows>> surfaces;
    std::vector<std::uint32_t> materials;
    Form_key key;
    material_relief relief;
    metal_fiber fiber;
    material_shape_instance instance;
};

struct Tables {
    id<MTLBuffer> record;
    std::vector<id<MTLAllocation>> reached;
};

struct Rays {
    std::vector<std::shared_ptr<const Form>> forms;
    std::vector<bool> panes;
    id<MTLAccelerationStructure> instances;
    Tables tables;
    std::vector<id<MTLAllocation>> reached;
};

struct Shapes {
    std::shared_ptr<const Library> library;
    std::vector<Placed_shape> placed;
    std::uint32_t edit;
    std::optional<Tables> plane;
    material_bounds bounds;
    std::shared_ptr<const Rays> rays;
    std::vector<std::shared_ptr<const Form>> earlier;

    auto scatters() const -> bool {
        return std::ranges::any_of(placed | std::views::transform(&Placed_shape::surfaces) | std::views::join, [](const auto& surface) static { return surface->scatters(); });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RECORDS]

inline auto stored(simd_float3 value) -> packed_float3 { return {.x = value.x, .y = value.y, .z = value.z}; }

inline auto loaded(packed_float3 value) -> simd_float3 { return {value.x, value.y, value.z}; }

inline auto whole(float length) -> std::uint32_t { return static_cast<std::uint32_t>(std::max(std::rint(length), 1.0F)); }

inline auto square(std::size_t side) -> MTLSize { return MTLSizeMake(side, side, 1U); }

inline auto handle(id<MTLTexture> _Nullable image) -> std::uint64_t { return image != nil ? std::bit_cast<std::uint64_t>(image.gpuResourceID) : 0U; }

template <typename... Fact>
    requires(... && std::is_trivially_copyable_v<Fact>)
auto facts(const Fact&... fact) -> std::vector<std::byte> {
    std::vector<std::byte> joined{};
    (..., joined.append_range(std::as_bytes(std::span{&fact, 1UZ})));
    return joined;
}

inline auto refused(std::string place, std::string reason, scheduling::Cause cause = scheduling::Cause::invalid) -> std::unexpected<scheduling::Failure> {
    return std::unexpected{scheduling::Failure{.cause = cause, .message = std::format("{} {}", place, reason), .place = std::move(place)}};
}

inline auto placed_at(std::string place) {
    return [place = std::move(place)](scheduling::Failure cause) mutable {
        cause.message = std::format("{}: {}", place, cause.message);
        cause.place = std::move(place);
        return cause;
    };
}

// --- [LIGHTING]

auto make_lighting(const Library& library, const material_light_rig& rig, std::shared_ptr<const Lighting> former = {}) -> std::expected<std::shared_ptr<const Lighting>, scheduling::Failure>;

// --- [SHAPES]

auto traces_rays(id<MTLDevice> device) -> bool;

auto formed_shapes(const Library& library, std::span<const material_shape> stated, std::optional<const Shapes&> former, std::vector<Held_bake>& bakes, const std::uint32_t* _Nullable cancelled)
    -> std::expected<std::shared_ptr<const Shapes>, scheduling::Failure>;

auto with_rays(const Shapes& shapes) -> std::expected<std::shared_ptr<const Shapes>, scheduling::Failure>;

}

struct material_lighting {
    explicit material_lighting(std::shared_ptr<const graphics::materials::Library> owner)
        : library{std::move(owner)} {}

    auto standing() const -> std::shared_ptr<const graphics::materials::Lighting> {
        const std::unique_lock held{turn};
        return lit;
    }

    auto edit(const material_light_rig& rig) -> std::expected<void, graphics::scheduling::Failure>;

    std::shared_ptr<const graphics::materials::Library> library;

private:
    std::shared_ptr<const graphics::materials::Lighting> lit{};
    std::mutex editing{};
    mutable std::mutex turn{};
};

#pragma clang assume_nonnull end
