#include <rasm/rhino/workspace.h>

#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <span>
#include <utility>
#include <variant>

#include "../scripting/handles.hpp"
#include "../scripting/interop.hpp"
#include "../scripting/session.hpp"
#include "state.hpp"

// --- [MODELS] --------------------------------------------------------------------------

namespace rasm::rhino::workspace {

namespace {

struct Components {
    ON_SimpleArray<int> edges;
    ON_SimpleArray<int> vertices;
};

struct Slide {
    bool across;
    bool absolute;
};

}

}

// --- [SERVICES] ------------------------------------------------------------------------

namespace rasm::rhino::workspace {

template <typename Geometry, typename Slider>
EdgeSlide<Geometry, Slider>::EdgeSlide(const Geometry& geometry, const ON_SimpleArray<int>& edges, const ON_SimpleArray<int>& vertices, double minimum_edge_length)
    : geometry_{geometry}, slider_{geometry_, edges, vertices, minimum_edge_length} {}

template <typename Geometry, typename Slider>
auto EdgeSlide<Geometry, Slider>::pick(const ON_3dPoint& point, bool across) const -> RasmRhinoEdgeSliderPick {
    bool positive{};
    double edge_length{};
    double offset{};
    const ON_3dPoint closest = slider_.ClosestPickPoint(point, across, positive, edge_length, offset);
    return {.point = std::bit_cast<RasmRhinoPoint>(closest), .edge_length = edge_length, .offset = offset, .side = positive ? RasmRhinoSlideSidePositive : RasmRhinoSlideSideNegative};
}

template <typename Geometry, typename Slider>
auto EdgeSlide<Geometry, Slider>::slide(ON_Geometry& output, bool across, bool absolute, double amount, double smoothness) -> std::expected<void, Refusal> {
    Geometry* const target = Geometry::Cast(&output);
    return target == nullptr                                              ? std::unexpected{Refusal::Mismatched}
           : slider_.Slide(*target, across, absolute, amount, smoothness) ? std::expected<void, Refusal>{}
                                                                          : std::unexpected{Refusal::Declined};
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace rasm::rhino::workspace {

namespace {

using MeshSlide = EdgeSlide<ON_Mesh, RhinoMeshEdgeSlider>;
using SubDSlide = EdgeSlide<ON_SubD, RhinoSubDEdgeSlider>;

#pragma clang unsafe_buffer_usage begin
auto indices_of(const std::int32_t* _Nullable indices, std::size_t count) noexcept -> std::expected<std::span<const std::int32_t>, Refusal> {
    return count != 0 && indices == nullptr ? std::unexpected{Refusal::Invalid} : std::expected<std::span<const std::int32_t>, Refusal>{std::span{indices, count}};
}
#pragma clang unsafe_buffer_usage end

auto simple_array_of(std::span<const std::int32_t> indices) -> ON_SimpleArray<int> {
    ON_SimpleArray<int> array{indices.size()};
    array.Append(static_cast<int>(indices.size()), indices.data());
    return array;
}

auto components_of(std::span<const std::int32_t> edges, std::span<const std::int32_t> vertices) -> std::expected<Components, Refusal> {
    return (edges.empty() && vertices.empty()) || !std::in_range<int>(edges.size()) || !std::in_range<int>(vertices.size())
               ? std::unexpected{Refusal::Outside}
               : std::expected<Components, Refusal>{Components{.edges = simple_array_of(edges), .vertices = simple_array_of(vertices)}};
}

auto across_of(RasmRhinoSlideDirection direction) noexcept -> std::expected<bool, Refusal> {
    switch (direction) {
    case RasmRhinoSlideDirectionAcross:
        return true;
    case RasmRhinoSlideDirectionAlong:
        return false;
    }
    return std::unexpected{Refusal::Invalid};
}

auto absolute_of(RasmRhinoSlideMeasure measure) noexcept -> std::expected<bool, Refusal> {
    switch (measure) {
    case RasmRhinoSlideMeasureAbsolute:
        return true;
    case RasmRhinoSlideMeasureProportional:
        return false;
    }
    return std::unexpected{Refusal::Invalid};
}

auto slide_of(const RasmRhinoEdgeSlide& slide) noexcept -> std::expected<Slide, Refusal> {
    return across_of(slide.direction).and_then([&slide](bool across) {
        return absolute_of(slide.measure).transform([across](bool absolute) { return Slide{.across = across, .absolute = absolute}; });
    });
}

template <typename Held, typename Geometry>
auto add(Pool<std::unique_ptr<EdgeSlider>>& sliders, const Geometry& geometry, const Components& components, double minimum_edge_length) -> std::expected<RasmRhinoHandle, Refusal> {
    return sliders.add([&](RasmRhinoHandle) { return std::make_unique<EdgeSlider>(std::in_place_type<Held>, geometry, components.edges, components.vertices, minimum_edge_length); });
}

auto add_slider(State& state, const ON_Geometry& geometry, const Components& components, double minimum_edge_length) -> std::expected<RasmRhinoEdgeSliderHandle, Refusal> {
    const ON_Mesh* const mesh = ON_Mesh::Cast(&geometry);
    const ON_SubD* const subd = ON_SubD::Cast(&geometry);
    const auto added = mesh != nullptr   ? add<MeshSlide>(state.edge_sliders, *mesh, components, minimum_edge_length)
                       : subd != nullptr ? add<SubDSlide>(state.edge_sliders, *subd, components, minimum_edge_length)
                                         : std::unexpected{Refusal::Mismatched};
    return added.transform([](RasmRhinoHandle handle) { return RasmRhinoEdgeSliderHandle{.handle = handle}; });
}

auto pick(State& state, RasmRhinoEdgeSliderHandle slider, const ON_3dPoint& point, bool across) -> std::expected<RasmRhinoEdgeSliderPick, Refusal> {
    return state.edge_sliders.find(slider.handle).transform([&point, across](std::unique_ptr<EdgeSlider>& held) {
        return held->visit([&point, across](const auto& edge_slide) { return edge_slide.pick(point, across); });
    });
}

auto slide(State& state, RasmRhinoEdgeSliderHandle slider, const RasmRhinoEdgeSlide& face, ON_Geometry& output) -> std::expected<void, Refusal> {
    return slide_of(face).and_then([&state, slider, &face, &output](const Slide& decoded) {
        return state.edge_sliders.find(slider.handle).and_then([&face, &output, decoded](std::unique_ptr<EdgeSlider>& held) {
            return held->visit([&face, &output, decoded](auto& edge_slide) { return edge_slide.slide(output, decoded.across, decoded.absolute, face.amount, face.smoothness); });
        });
    });
}

}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

RasmRhinoStatus rasm_rhino_workspace_edge_slider_add(RasmRhinoSession* _Nonnull session,
                                                     const void* _Nonnull geometry,
                                                     const int32_t* _Nullable edges,
                                                     size_t edge_count,
                                                     const int32_t* _Nullable vertices,
                                                     size_t vertex_count,
                                                     double minimum_edge_length,
                                                     RasmRhinoEdgeSliderHandle* _Nonnull slider) noexcept {
    rasm::rhino::workspace::State& state = *session->workspace;
    const auto added = rasm::rhino::workspace::indices_of(edges, edge_count)
                           .and_then([vertices, vertex_count](std::span<const int32_t> edge_indices) {
                               return rasm::rhino::workspace::indices_of(vertices, vertex_count).and_then([edge_indices](std::span<const int32_t> vertex_indices) {
                                   return rasm::rhino::workspace::components_of(edge_indices, vertex_indices);
                               });
                           })
                           .and_then([&state, geometry, minimum_edge_length](const rasm::rhino::workspace::Components& components) {
                               return rasm::rhino::workspace::add_slider(state, *static_cast<const ON_Geometry*>(geometry), components, minimum_edge_length);
                           });
    return rasm::rhino::status_of(added, *slider);
}

RasmRhinoStatus rasm_rhino_workspace_edge_slider_pick(
    RasmRhinoSession* _Nonnull session, RasmRhinoEdgeSliderHandle slider, RasmRhinoPoint point, RasmRhinoSlideDirection direction, RasmRhinoEdgeSliderPick* _Nonnull pick) noexcept {
    rasm::rhino::workspace::State& state = *session->workspace;
    const auto picked =
        rasm::rhino::workspace::across_of(direction).and_then([&state, slider, point](bool across) { return rasm::rhino::workspace::pick(state, slider, std::bit_cast<ON_3dPoint>(point), across); });
    return rasm::rhino::status_of(picked, *pick);
}

RasmRhinoStatus rasm_rhino_workspace_edge_slider_slide(RasmRhinoSession* _Nonnull session, RasmRhinoEdgeSliderHandle slider, RasmRhinoEdgeSlide slide, void* _Nonnull geometry) noexcept {
    return rasm::rhino::status_of(rasm::rhino::workspace::slide(*session->workspace, slider, slide, *static_cast<ON_Geometry*>(geometry)));
}

RasmRhinoStatus rasm_rhino_workspace_edge_slider_remove(RasmRhinoSession* _Nonnull session, RasmRhinoEdgeSliderHandle slider) noexcept {
    return rasm::rhino::status_of(session->workspace->edge_sliders.remove(slider.handle));
}
