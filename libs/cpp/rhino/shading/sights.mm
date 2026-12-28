#include "sights.hpp"

#import <Metal/Metal.h>
#include <simd/matrix_types.h>
#include <simd/vector_types.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/traversal.hpp"
#include "pieces.hpp"
#include "pixels.hpp"
#include "rhino/arguments.hpp"
#include "rhino/errors.h"
#include "rhino/errors.hpp"
#include "rhino/geometry.hpp"
#include "rhino/identities.h"
#include "rhino/identities.hpp"
#include "rhino/pixels.h"
#include "rhino/viewport/captures.hpp"
#include "rhino/viewport/passes.hpp"
#include "surfaces.h"

using data::outcomes::borrowed;
using data::outcomes::traverse;

namespace rhino::shading {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

static_assert(std::to_underlying(rhino_shading_no_slot) == std::to_underlying(rhino_shading_absent));

struct Placed {
    std::reference_wrapper<const CRhinoObject> top;
    std::reference_wrapper<const CRhinoObject> object;
    ON_Xform to_document;
};

struct Clipping {
    Section section;
    std::optional<ON_ClippingPlane> source;
};

struct Moved {
    ON_UUID object;
    ON_Xform motion;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LOOKUPS]

auto piece_in(const CRhinoObject& holder, const ON_UUID& id) -> std::expected<std::reference_wrapper<const CRhinoObject>, values::Rhino_error> {
    return values::as<CRhinoInstanceObject>(holder)
        .and_then([](const CRhinoInstanceObject& instance) static { return values::present(instance.InstanceDefinition(), values::Rhino_error::missing); })
        .and_then([&id](const CRhinoInstanceDefinition& definition) {
            ON_SimpleArray<const CRhinoObject*> members;
            definition.GetObjects(members);
            const auto found = std::ranges::find_if(members, [&id](const CRhinoObject* member) { return member != nullptr && member->ModelObjectId() == id; });
            return values::present(found != members.end() ? *found : nullptr, values::Rhino_error::missing);
        });
}

auto place_of(const CRhinoDoc& document, const Surface& surface, std::span<const Moved> moved) -> std::expected<Placed, values::Rhino_error> {
    const auto path = std::views::concat(surface.instances, std::views::single(surface.object));
    const auto top = *path.begin();
    return values::present(CRhinoObject::FromId(document.RuntimeSerialNumber(), top), values::Rhino_error::missing).and_then([&](const CRhinoObject& first) {
        const auto drag = std::ranges::find(moved, top, &Moved::object);
        const auto start = std::expected<Placed, values::Rhino_error>{Placed{.top = first, .object = first, .to_document = drag != moved.end() ? drag->motion : ON_Xform::IdentityTransformation}};
        return std::ranges::fold_left(path | std::views::drop(1), start, [](std::expected<Placed, values::Rhino_error> held, const ON_UUID& next) static {
            return std::move(held).and_then([&next](const Placed& at) {
                return piece_in(at.object, next).transform([&at](const CRhinoObject& inner) {
                    const auto* const instance = CRhinoInstanceObject::Cast(&at.object.get());
                    return Placed{.top = at.top, .object = inner, .to_document = at.to_document * instance->InstanceXform()};
                });
            });
        });
    });
}

auto moved_objects(const CRhinoDisplayPipeline& pipeline) -> std::vector<Moved> {
    return std::views::indices(pipeline.GetObjectCount())
           | std::views::filter([&](int index) { return pipeline.ObjectHasTransform(index) && pipeline.GetObject(index) != nullptr; })
           | std::views::transform([&](int index) { return Moved{.object = pipeline.GetObject(index)->ModelObjectId(), .motion = *pipeline.GetObjectTransform(index)}; })
           | std::ranges::to<std::vector>();
}

// --- [VISIBILITY]

auto shows(const CRhinoDisplayPipeline& pipeline, const CRhinoDoc& document, const ON_UUID& viewport, const Placed& placed) -> bool {
    const CRhinoObject& top = placed.top;
    const auto layer = placed.object.get().Attributes().m_layer_index;
    const bool layer_known = layer >= 0 && layer < document.m_layer_table.LayerCount();
    const auto active = viewport::active_viewport_of(pipeline).transform([&](const CRhinoViewport& view) { return top.IsActiveInViewport(view); });
    auto box = placed.object.get().BoundingBox();
    const bool placed_box = box.IsValid() && box.Transform(placed.to_document);
    return top.IsVisible() && top.PerViewportIsVisible(viewport) && active.value_or(true) && (!layer_known || document.m_layer_table[layer].IsVisible()) && (!placed_box || pipeline.IsVisible(box));
}

auto clippings_of(const CRhinoDisplayPipeline& pipeline, const CRhinoDoc& document) -> std::vector<Clipping> {
    const auto of_engine = [&](const CRhinoDisplayEngine& engine) {
        return engine.ClippingPlanes() | std::views::filter(&ON_ClippingPlaneInfo::m_bEnabled) | std::views::transform([&](const ON_ClippingPlaneInfo& info) {
            const auto source = borrowed(CRhinoObject::FromId(document.RuntimeSerialNumber(), info.m_plane_id)).and_then([](const CRhinoObject& object) static {
                return borrowed(CRhinoClippingPlaneObject::Cast(&object));
            });
            return Clipping{
                .section = {.plane = info.m_plane_equation, .depth = info.DepthEnabled() ? info.Depth() : std::numeric_limits<double>::infinity()},
                .source = source.transform(&CRhinoClippingPlaneObject::ClippingPlane)
            };
        }) | std::ranges::to<std::vector>();
    };
    return borrowed(pipeline.Engine())
        .and_then([](const CRhinoDisplayEngine& engine) static { return borrowed(engine.UseClipPlanes() ? &engine : nullptr); })
        .transform(of_engine)
        .value_or(std::vector<Clipping>{});
}

auto clips(const Clipping& clipping, const CRhinoObject& object) -> bool {
    const auto participates = [&object](const ON_ClippingPlane& plane) {
        const auto* const objects = plane.ObjectClipParticipationList();
        const auto* const layers = plane.LayerClipParticipationList();
        const bool listed = (objects != nullptr && objects->FindUuid(object.ModelObjectId())) || (layers != nullptr && std::ranges::contains(*layers, object.Attributes().m_layer_index));
        return !plane.ParticipationListsEnabled() || listed != plane.ClipParticipationListsAreExclusionLists();
    };
    return clipping.source.transform(participates).value_or(true);
}

// --- [RECORDS]

auto column(const ON_Xform& xform, int index) -> simd_float3 {
    return {static_cast<float>(xform.m_xform[0][index]), static_cast<float>(xform.m_xform[1][index]), static_cast<float>(xform.m_xform[2][index])};
}

auto affine(const ON_Xform& xform) -> simd_float4x3 { return {.columns = {column(xform, 0), column(xform, 1), column(xform, 2), column(xform, 3)}}; }

auto cut_of(const Section& section, const ON_Xform& to_document) -> rhino_shading_cut {
    const std::array plane{section.plane.x, section.plane.y, section.plane.z, section.plane.d};
    const auto lane = [&](int index) {
        return static_cast<float>(
            std::ranges::fold_left(std::views::indices(4), 0.0, [&](double sum, int row) { return sum + plane[static_cast<std::size_t>(row)] * to_document.m_xform[row][index]; }));
    };
    return {.plane = {lane(0), lane(1), lane(2), lane(3)}, .depth = static_cast<float>(section.depth), .reserved = {}};
}

}

auto metal_clip(const ON_Xform& to_clip) -> simd_float4x4 {
    const auto& m = to_clip.m_xform;
    const auto lanes = [&m](int index) {
        return simd_float4{static_cast<float>(m[0][index]), static_cast<float>(m[1][index]), static_cast<float>(0.5 * (m[3][index] - m[2][index])), static_cast<float>(m[3][index])};
    };
    return {.columns = {lanes(0), lanes(1), lanes(2), lanes(3)}};
}

// --- [SURFACES]

auto Surface::of(const rhino_shaded_surface& stated) -> std::expected<Surface, values::Rhino_error> {
    const auto faces = values::elements_of(stated.faces, stated.face_count).and_then([](std::span<const rhino_component_index> rows) static { return traverse(rows, values::component_index_of); });
    const auto instances = values::elements_of(stated.instances_outermost_first, stated.instance_count).transform([](std::span<const rhino_uuid> rows) static {
        return rows | std::views::transform([](const rhino_uuid& id) static { return std::bit_cast<ON_UUID>(id); }) | std::ranges::to<std::vector>();
    });
    const auto mapping = values::decode_optional(borrowed(stated.texture_mapping == nullptr ? nullptr : &stated),
        [](const rhino_shaded_surface& held) static { return values::as<ON_TextureMapping>(held.texture_mapping).transform([](const ON_TextureMapping& found) static { return found; }); });
    const auto made = [&stated](std::vector<ON_COMPONENT_INDEX> parts, std::vector<ON_UUID> path, std::optional<ON_TextureMapping> laid, const ON_Xform& to_material) {
        return Surface{
            .object = std::bit_cast<ON_UUID>(stated.object),
            .instances = std::move(path),
            .faces = std::move(parts),
            .to_material = to_material,
            .mapping = std::move(laid),
            .slot = stated.slot,
            .translucent = stated.translucent
        };
    };
    return values::require(stated.slot != rhino_shading_no_slot, values::Rhino_error::out_of_range).and_then([&] {
        return values::build_from(made, faces, instances, mapping, values::check(std::bit_cast<ON_Xform>(stated.object_to_material_meters)));
    });
}

// --- [DRAWS]

auto Draw::operator==(const Draw& other) const -> bool { return same_triangles(other) && coordinates == other.coordinates && to_document == other.to_document && sections == other.sections; }

auto Draw::same_triangles(const Draw& other) const -> bool {
    return surface == other.surface && piece == other.piece && triangles.first == other.triangles.first && triangles.count == other.triangles.count;
}

auto Draw::to_piece() const -> ON_Xform { return to_document * ON_Xform::TranslationTransformation(piece->origin - ON_3dPoint::Origin); }

// --- [SIGHTS]

auto Sight::of(CRhinoDisplayPipeline& pipeline, const viewport::Pass& pass, std::shared_ptr<const std::vector<Surface>> surfaces, Pieces& pieces) -> std::expected<Sight, values::Rhino_error> {
    const auto device = pass.encoder.device;
    const auto build = [&](const ON_Xform& world_to_clip, const CRhinoDoc& document) {
        const auto viewport_id = std::bit_cast<ON_UUID>(pass.metadata.get().viewport);
        const auto& view = pipeline.VP();
        const rhino_region& port = pass.metadata.get().viewport_port;
        const auto moved = moved_objects(pipeline);
        const auto clippings = clippings_of(pipeline, document);
        const auto draws_of = [&](std::size_t index) {
            const Surface& surface = (*surfaces)[index];
            const auto drawn = [&](const Placed& placed) {
                return pieces.find(device, placed.object).and_then([&](std::shared_ptr<const Piece> piece) {
                    const auto laid = values::decode_optional(surface.mapping, [&](const ON_TextureMapping& mapping) { return pieces.coordinates(placed.object, mapping); });
                    const auto sections = clippings
                                          | std::views::filter([&](const Clipping& clipping) { return clips(clipping, placed.top); })
                                          | std::views::transform(&Clipping::section)
                                          | std::views::take(std::size_t{rhino_shading_most_cuts})
                                          | std::ranges::to<std::vector>();
                    const auto rows = [&](const std::vector<rhino_range>& ranges, std::optional<id<MTLBuffer>> coordinates) {
                        return ranges | std::views::transform([&](const rhino_range& triangles) {
                            return Draw{.surface = index, .piece = piece, .coordinates = coordinates.value_or(nil), .triangles = triangles, .to_document = placed.to_document, .sections = sections};
                        }) | std::ranges::to<std::vector>();
                    };
                    return values::build_from(rows, piece->triangles(surface.faces), laid);
                });
            };
            return place_of(document, surface, moved).and_then([&](const Placed& placed) {
                return values::require(shows(pipeline, document, viewport_id, placed), values::Rhino_error::declined).and_then([&] { return drawn(placed); });
            });
        };
        const auto found = std::views::indices(surfaces->size()) | std::views::transform(draws_of) | std::ranges::to<std::vector>();
        return Sight{
            .viewport_id = viewport_id,
            .stereo_eye = pipeline.ActiveStereoProjection(),
            .size = port.width > 0 && port.height > 0 ? ON_2iSize{port.width, port.height} : ON_2iSize{pass.metadata.get().frame_width, pass.metadata.get().frame_height},
            .world_to_clip = world_to_clip,
            .eye = view.CameraLocation(),
            .toward = view.CameraZ(),
            .perspective = view.IsPerspectiveProjection(),
            .meters = ON::UnitScale(document.Properties().ModelUnitsAndTolerances().m_unit_system, ON::LengthUnitSystem::Meters),
            .format = pass.format,
            .surfaces = surfaces,
            .draws = found | std::views::transform([](const auto& drawn) static { return drawn.value_or(std::vector<Draw>{}); }) | std::views::join | std::ranges::to<std::vector>(),
            .outcomes = found | std::views::transform([](const auto& drawn) static { return drawn ? rhino_status_done : values::status_of(drawn.error()); }) | std::ranges::to<std::vector>()
        };
    };
    return values::build_from(build, values::present(pass.projection(), values::Rhino_error::unsupported), values::present(pipeline.GeometrySource(), values::Rhino_error::missing));
}

auto Sight::shows_same(const Sight& other) const -> bool {
    return viewport_id == other.viewport_id && stereo_eye == other.stereo_eye && size.cx == other.size.cx && size.cy == other.size.cy && world_to_clip == other.world_to_clip
           && surfaces == other.surfaces && draws == other.draws;
}

auto Sight::records() const -> Records {
    struct Counted {
        Records records;
        std::uint32_t triangles;
    };

    const ON_Xform to_eye = ON_Xform::DiagonalTransformation(meters) * ON_Xform::TranslationTransformation(ON_3dPoint::Origin - eye);
    const auto add = [&](Counted held, const Draw& draw) {
        const Surface& surface = (*surfaces)[draw.surface];
        const ON_Xform to_document = draw.to_piece();
        const ON_Xform to_material = draw.coordinates != nil ? surface.to_material : surface.to_material * ON_Xform::TranslationTransformation(draw.piece->origin - ON_3dPoint::Origin);
        const auto first_cut = static_cast<std::uint32_t>(held.records.cuts.size());
        held.records.cuts.append_range(draw.sections | std::views::transform([&](const Section& section) { return cut_of(section, to_document); }));
        held.records.draws.push_back(
            {.to_clip = metal_clip(world_to_clip * to_document),
                .to_eye = affine(to_eye * to_document),
                .to_material = affine(to_material),
                .vertices = draw.piece->vertices.gpuAddress,
                .coordinates = draw.coordinates.gpuAddress,
                .corners = draw.piece->corners.gpuAddress,
                .first = held.triangles,
                .count = draw.triangles.count,
                .offset = draw.triangles.first,
                .slot = surface.slot,
                .first_cut = first_cut,
                .cut_count = static_cast<std::uint32_t>(draw.sections.size())});
        held.triangles += draw.triangles.count;
        return held;
    };
    return std::ranges::fold_left(draws, Counted{.records = {}, .triangles = 0U}, add).records;
}

auto Sight::allocations() const -> std::vector<id<MTLAllocation>> {
    auto found = draws
                 | std::views::transform([](const Draw& draw) static { return std::array<id<MTLAllocation>, 3>{draw.piece->vertices, draw.piece->corners, draw.coordinates}; })
                 | std::ranges::to<std::vector>();
    auto held = found | std::views::join | std::views::filter([](id<MTLAllocation> allocation) static { return allocation != nil; }) | std::ranges::to<std::vector>();
    const auto address = [](id<MTLAllocation> allocation) static { return std::bit_cast<std::uintptr_t>((__bridge const void*)allocation); };
    std::ranges::sort(held, {}, address);
    const auto repeated = std::ranges::unique(held);
    held.erase(repeated.begin(), repeated.end());
    return held;
}

}
