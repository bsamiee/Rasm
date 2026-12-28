#pragma once

#import <Metal/Metal.h>

#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <vector>

#include "pieces.hpp"
#include "pixels.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/identities.h"
#include "rhino/viewport/passes.hpp"
#include "surfaces.h"

namespace rhino::shading {

// --- [TYPES] ---------------------------------------------------------------------------

struct Surface {
    ON_UUID object;
    std::vector<ON_UUID> instances;
    std::vector<ON_COMPONENT_INDEX> faces;
    ON_Xform to_material;
    std::optional<ON_TextureMapping> mapping;
    std::uint32_t slot;
    bool translucent;

    static auto of(const rhino_shaded_surface& stated) -> std::expected<Surface, values::Rhino_error>;

    auto covers_object() const -> bool { return instances.empty() && faces.empty(); }
};

struct Section {
    ON_PlaneEquation plane;
    double depth;

    auto operator==(const Section& other) const -> bool { return plane == other.plane && depth == other.depth; }
};

struct Draw {
    std::size_t surface;
    std::shared_ptr<const Piece> piece;
    id<MTLBuffer> _Nullable coordinates;
    rhino_range triangles;
    ON_Xform to_document;
    std::vector<Section> sections;

    auto operator==(const Draw& other) const -> bool;

    auto same_triangles(const Draw& other) const -> bool;

    auto to_piece() const -> ON_Xform;
};

struct Records {
    std::vector<rhino_shading_draw> draws;
    std::vector<rhino_shading_cut> cuts;
};

struct Sight {
    ON_UUID viewport_id;
    int stereo_eye;
    ON_2iSize size;
    ON_Xform world_to_clip;
    ON_3dPoint eye;
    ON_3dVector toward;
    bool perspective;
    double meters;
    viewport::Pass::Format format;
    std::shared_ptr<const std::vector<Surface>> surfaces;
    std::vector<Draw> draws;
    std::vector<rhino_status> outcomes;
    std::uint64_t generation{};

    static auto of(CRhinoDisplayPipeline& pipeline, const viewport::Pass& pass, std::shared_ptr<const std::vector<Surface>> surfaces, Pieces& pieces) -> std::expected<Sight, values::Rhino_error>;

    auto shows_same(const Sight& other) const -> bool;

    auto records() const -> Records;

    auto allocations() const -> std::vector<id<MTLAllocation>>;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto metal_clip(const ON_Xform& to_clip) -> simd_float4x4;

}
