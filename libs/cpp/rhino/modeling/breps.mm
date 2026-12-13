#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <boost/scope/scope_exit.hpp>

#include <algorithm>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/core/status.hpp"
#include "rhino/modeling/modeling.h"

namespace rasm::rhino::modeling {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Component>
auto mark(ON_ObjectArray<Component>& components, ON_U Component::* user, std::span<const std::int32_t> marks) -> void {
    std::ranges::for_each(std::views::indices(components.Count()), [&](int index) { components[index].*user = ON_U{.i = marks[static_cast<std::size_t>(index)]}; });
}

auto merge_cylindrical_faces(std::int32_t face0, std::int32_t face1, const ON_Brep& brep, double tolerance, double angle_tolerance) -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    const ON_COMPONENT_INDEX first{ON_COMPONENT_INDEX::brep_face, face0};
    const ON_COMPONENT_INDEX second{ON_COMPONENT_INDEX::brep_face, face1};
    return require(brep.Face(first) != nullptr && brep.Face(second) != nullptr, Refusal::out_of_range).and_then([&] { return require(first != second, Refusal::invalid); }).and_then([&] {
        return modify(std::unique_ptr<ON_Brep>{ON_Brep::New(brep)},
            [first, second, tolerance, angle_tolerance](ON_Brep& merged) { return RhinoMergeCylindricalFaces(merged, first, second, tolerance, angle_tolerance); });
    });
}

auto edge_separation(const ON_BrepEdge& edge, const ON_BrepEdge& original, double join_tolerance) -> double {
    const auto start = edge.PointAtStart();
    const auto end = edge.PointAtEnd();
    const auto old_start = original.PointAtStart();
    const auto old_end = original.PointAtEnd();
    const auto endpoints = std::min(std::max(start.DistanceTo(old_start), end.DistanceTo(old_end)), std::max(start.DistanceTo(old_end), end.DistanceTo(old_start)));
    const auto interior = [&] {
        ON_Line minimum = ON_Line::NanLine;
        ON_Line maximum = ON_Line::NanLine;
        const bool measured = ON_Curve::GetCurveSeparation(edge, edge.Domain(), original, original.Domain(), minimum, nullptr, nullptr, maximum, nullptr, nullptr);
        return measured && maximum.from.IsValid() && maximum.to.IsValid() ? maximum.Length() : join_tolerance;
    };
    return edge.IsLinear(0.0) && original.IsLinear(0.0) ? endpoints : std::max(endpoints, interior());
}

auto joined_edge_tolerance(const ON_BrepEdge& edge, const ON_Brep& original, double join_tolerance) -> std::expected<double, Refusal> {
    const auto measure = [&](const ON_BrepEdge& source) { return source.m_tolerance + (source.m_edge_index == edge.m_edge_index ? 0.0 : edge_separation(edge, source, join_tolerance)); };
    const auto from_trim = [&](int index) {
        return present(original.Trim(index), Refusal::failed).and_then([](const ON_BrepTrim& trim) static { return present(trim.Edge(), Refusal::failed); }).transform(measure);
    };
    return std::ranges::fold_left(edge.m_ti, std::expected<double, Refusal>{0.0}, [&](std::expected<double, Refusal> prior, int index) {
        return prior.and_then([&](double largest) { return from_trim(index).transform([largest](double value) { return std::max(largest, value); }); });
    }).and_then([](double bound) static { return ON_IsValid(bound) ? std::expected<double, Refusal>{bound} : std::unexpected{Refusal::failed}; });
}

auto combine_topology(const ON_Brep& brep, std::span<const std::int32_t> vertex_marks, std::span<const std::int32_t> edge_marks, double tolerance, std::optional<bool&> complete)
    -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    const auto aligned = vertex_marks.size() == brep.m_V.UnsignedCount() && edge_marks.size() == brep.m_E.UnsignedCount();
    auto owned = std::unique_ptr<ON_Brep>{aligned ? ON_Brep::New(brep) : nullptr};
    return require(owned != nullptr, aligned ? Refusal::out_of_memory : Refusal::mismatched).and_then([&] { return require(brep.IsValid(), Refusal::invalid); }).and_then([&] {
        auto& combined = *owned;
        mark(combined.m_V, &ON_BrepVertex::m_vertex_user, vertex_marks);
        mark(combined.m_E, &ON_BrepEdge::m_edge_user, edge_marks);
        const bool all = RhinoBrepCombineMarkedVerticesAndEdges(combined, tolerance, false);
        constexpr auto remains = [](int index) { return index >= 0; };
        const bool changed = std::ranges::count_if(combined.m_V, remains, &ON_BrepVertex::m_vertex_index) < brep.m_V.Count()
                             || std::ranges::count_if(combined.m_E, remains, &ON_BrepEdge::m_edge_index) < brep.m_E.Count();
        auto seams = combined.m_E | std::views::filter([](const ON_BrepEdge& edge) static { return edge.m_edge_index >= 0 && edge.TrimCount() > 1 && edge.m_tolerance < 0; });
        const auto repair = [&](ON_BrepEdge& edge) {
            // Standalone openNURBS can leave a joined edge unset. Its original trim indices survive until Compact.
            return combined.SetEdgeTolerance(edge) && edge.m_tolerance >= 0 ? std::expected<void, Refusal>{}
                                                                            : joined_edge_tolerance(edge, brep, tolerance).transform([&](double bound) { edge.m_tolerance = bound; });
        };
        return require(changed, Refusal::declined)
            .and_then([&] { return try_for_each(seams, repair); })
            .and_then([&] {
                combined.Compact();
                combined.SetTolerancesBoxesAndFlags(true);
                return require(combined.IsValid(), Refusal::invalid);
            })
            .transform([&] {
                std::ranges::for_each(complete, [all](bool& out) { out = all; });
                return std::move(owned);
            });
    });
}

auto topology_edit(ON_Brep& staged, const rasm_rhino_brep_topology_edit& edit) -> std::expected<void, Refusal> {
    switch (edit.kind) {
    case rasm_rhino_brep_topology_kind_collapse_edge: {
        const auto& [edge, vertex, close_gap, _] = edit.edit.collapse;
        return require(staged.Edge({ON_COMPONENT_INDEX::brep_edge, edge}) != nullptr && (vertex == -1 || staged.Vertex({ON_COMPONENT_INDEX::brep_vertex, vertex}) != nullptr), Refusal::out_of_range)
            .and_then([&] { return require(staged.CollapseEdge(edge, close_gap, vertex), Refusal::declined); })
            .transform([&] {
                staged.Compact();
                staged.SetTolerancesBoxesAndFlags(true, true);
            });
    }
    case rasm_rhino_brep_topology_kind_disconnect_edge:
        return require(staged.Edge({ON_COMPONENT_INDEX::brep_edge, edit.edit.edge}) != nullptr, Refusal::out_of_range).and_then([&] {
            return require(staged.DisconnectEdgeFaces(edit.edit.edge), Refusal::declined);
        });
    case rasm_rhino_brep_topology_kind_unnest:
        return enumerator_of(edit.edit.unnest.curves).and_then([&](rasm_rhino_unnest_curves curves) {
            return require(staged.RemoveNesting(edit.edit.unnest.extract_single_segments, curves != rasm_rhino_unnest_curves_trims, curves != rasm_rhino_unnest_curves_edges), Refusal::declined);
        });
    }
    return std::unexpected{Refusal::invalid};
}

auto split_disjoint(const ON_Brep& source, ON_SimpleArray<ON_Geometry*>& out, ON_SimpleArray<int>& origins) -> std::expected<void, Refusal> {
    ON_Brep staged{source};
    std::ranges::for_each(staged.m_F, [](ON_BrepFace& face) { face.m_face_user = ON_U{.j = {0, face.m_face_index}}; });
    ON_SimpleArray<ON_Brep*> pieces;
    const auto cleanup = boost::scope::scope_exit{[&] { std::ranges::for_each(pieces, [](ON_Brep* piece) { const std::unique_ptr<ON_Brep> discarded{piece}; }); }};
    ON_ClassArray<ON_SimpleArray<int>> keys;
    const bool separated = RhinoSeparateBreps(staged, pieces, &keys);
    ON_SimpleArray<ON_Geometry*> geometry;
    ON_SimpleArray<int> faces;
    const auto aligned = [&] {
        return pieces.Count() > 1 && pieces.Count() == keys.Count()
               && std::ranges::all_of(std::views::zip(pieces, keys), [&](const auto& row) {
                      const auto& [piece, face_ids] = row;
                      return piece != nullptr && piece->m_F.Count() == face_ids.Count()
                             && std::ranges::all_of(face_ids, [&](int index) { return index >= 0 && index < source.m_F.Count(); });
                  })
               && std::ranges::fold_left(keys, std::size_t{0}, [](std::size_t count, const ON_SimpleArray<int>& ids) { return count + ids.UnsignedCount(); })
                      == source.m_F.UnsignedCount();
    };
    const auto collect = [&] {
        return require(aligned(), Refusal::failed)
            .and_then([&] { return require(geometry.Reserve(pieces.UnsignedCount()) && faces.Reserve(source.m_F.UnsignedCount()), Refusal::out_of_memory); })
            .transform([&] {
                std::ranges::for_each(std::views::zip(pieces, keys), [&](auto row) {
                    auto&& [piece, face_ids] = row;
                    faces.Append(face_ids.Count(), face_ids.Array());
                    geometry.Append(std::exchange(piece, nullptr));
                });
            });
    };
    return (separated ? collect() : require(pieces.Count() == 0 && keys.Count() == 0 && staged.LabelConnectedComponents() <= 1, Refusal::failed)).transform([&] {
        out = std::move(geometry);
        origins = std::move(faces);
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_modeling_cylindrical_faces_merge(
    const void* brep, int32_t face0, int32_t face1, double tolerance, double angle_tolerance, void* _Nullable* _Nonnull merged) noexcept {
    return boundary(borrowed(merged), [brep, face0, face1, tolerance, angle_tolerance] {
        return build_from(std::bind_front(merge_cylindrical_faces, face0, face1), geometry_of<ON_Brep>(brep), positive(tolerance), positive(angle_tolerance));
    });
}

extern "C" rasm_rhino_status rasm_rhino_modeling_topology_combine(const void* brep,
    const int32_t* _Nullable vertex_marks,
    size_t vertex_count,
    const int32_t* _Nullable edge_marks,
    size_t edge_count,
    double tolerance,
    void* _Nullable* _Nonnull combined,
    bool* _Nullable complete) noexcept {
    std::ranges::for_each(borrowed(complete), [](bool& out) { out = false; });
    return boundary(borrowed(combined), [=] {
        return build_from(
            std::bind_back(combine_topology, borrowed(complete)), geometry_of<ON_Brep>(brep), elements_of(vertex_marks, vertex_count), elements_of(edge_marks, edge_count), positive(tolerance));
    });
}

extern "C" rasm_rhino_status rasm_rhino_modeling_brep_edit(const void* brep, rasm_rhino_brep_topology_edit edit, void* _Nullable* _Nonnull result) noexcept {
    return boundary(borrowed(result), [=] {
        return geometry_of<ON_Brep>(brep).and_then([&](const ON_Brep& source) {
            auto staged = std::unique_ptr<ON_Brep>{ON_Brep::New(source)};
            return require(staged != nullptr, Refusal::out_of_memory)
                .and_then([&] { return topology_edit(*staged, edit); })
                .and_then([&] { return require(staged->IsValid(), Refusal::invalid); })
                .transform([&] { return std::move(staged); });
        });
    });
}

extern "C" rasm_rhino_status rasm_rhino_modeling_brep_split_disjoint(const void* brep, void* pieces, void* face_origins) noexcept {
    return boundary(
        [=](ON_SimpleArray<ON_Geometry*>& out, ON_SimpleArray<int>& origins) {
            return geometry_of<ON_Brep>(brep).and_then([&](const ON_Brep& source) {
                return require(source.IsValidTopology(), Refusal::invalid).and_then([&] { return split_disjoint(source, out, origins); });
            });
        },
        borrowed(static_cast<ON_SimpleArray<ON_Geometry*>*>(pieces)),
        borrowed(static_cast<ON_SimpleArray<int>*>(face_origins)));
}

}
