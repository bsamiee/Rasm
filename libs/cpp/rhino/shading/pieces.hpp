#pragma once

#import <Metal/Metal.h>
#include <ankerl/unordered_dense.h>

#include <cstdint>
#include <expected>
#include <memory>
#include <span>
#include <variant>
#include <vector>

#include "pixels.hpp"
#include "rhino/errors.hpp"
#include "rhino/identities.h"

namespace rhino::shading {

// --- [TYPES] ---------------------------------------------------------------------------

struct Render_meshes {
    std::vector<std::shared_ptr<const ON_Mesh>> meshes;
    ON_COMPONENT_INDEX::TYPE face;

    auto operator==(const Render_meshes&) const -> bool = default;
};

struct Limit_mesh {
    ON_SubDMesh mesh;

    auto operator==(const Limit_mesh& other) const -> bool { return mesh.ContentSerialNumber() == other.mesh.ContentSerialNumber(); }
};

struct Piece {
    std::variant<Render_meshes, Limit_mesh> source;
    ON_3dPoint origin;
    id<MTLBuffer> _Nonnull vertices;
    id<MTLBuffer> _Nonnull corners;
    std::vector<std::uint32_t> starts;
    std::vector<unsigned int> labels;

    static auto of(id<MTLDevice> _Nonnull device, std::variant<Render_meshes, Limit_mesh> source) -> std::expected<std::shared_ptr<const Piece>, values::Rhino_error>;

    auto triangles(std::span<const ON_COMPONENT_INDEX> faces) const -> std::expected<std::vector<rhino_range>, values::Rhino_error>;

    auto coordinates(const ON_TextureMapping& mapping) const -> std::expected<id<MTLBuffer>, values::Rhino_error>;

private:
    auto part(std::size_t index) const -> rhino_range;

    auto parts(ON_COMPONENT_INDEX face) const -> std::expected<std::vector<rhino_range>, values::Rhino_error>;
};

class Pieces {
public:
    auto find(id<MTLDevice> _Nonnull device, const CRhinoObject& object) -> std::expected<std::shared_ptr<const Piece>, values::Rhino_error>;

    auto coordinates(const CRhinoObject& object, const ON_TextureMapping& mapping) -> std::expected<id<MTLBuffer>, values::Rhino_error>;

    auto age() -> void;

private:
    struct Laid {
        ON__UINT32 mapping;
        id<MTLBuffer> _Nonnull coordinates;
        std::uint64_t used;
    };

    struct Held {
        std::shared_ptr<const Piece> piece;
        std::vector<Laid> laid{};
        std::uint64_t used{};
    };

    std::uint64_t look_{};
    ankerl::unordered_dense::map<unsigned int, Held> held_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline constexpr auto packed = [](const auto& at) static { return packed_float3{.x = static_cast<float>(at.x), .y = static_cast<float>(at.y), .z = static_cast<float>(at.z)}; };

}
