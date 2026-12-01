#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <span>
#include <utility>
#include <variant>

#include "input/input.h"
#include "input/state.hpp"
#include "runtime/handles.hpp"
#include "runtime/interop.hpp"
#include "runtime/session.hpp"

namespace rasm::rhino::input {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Components {
    ON_SimpleArray<int> edges;
    ON_SimpleArray<int> vertices;
};

struct Slide {
    bool across;
    bool absolute;
};

}

// --- [SERVICES] ------------------------------------------------------------------------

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

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

using MeshSlide = EdgeSlide<ON_Mesh, RhinoMeshEdgeSlider>;
using SubDSlide = EdgeSlide<ON_SubD, RhinoSubDEdgeSlider>;

auto components_of(std::span<const std::int32_t> edges, std::span<const std::int32_t> vertices) -> std::expected<Components, Refusal> {
    return (edges.empty() && vertices.empty()) || !std::in_range<int>(edges.size()) || !std::in_range<int>(vertices.size())
               ? std::unexpected{Refusal::Outside}
               : std::expected<Components, Refusal>{Components{.edges = simple_array_of(edges), .vertices = simple_array_of(vertices)}};
}

auto slide_of(const RasmRhinoEdgeSlide& slide) noexcept -> std::expected<Slide, Refusal> {
    return boolean_of<RasmRhinoSlideDirectionAlong, RasmRhinoSlideDirectionAcross>(slide.direction).and_then([&slide](bool across) {
        return boolean_of<RasmRhinoSlideMeasureProportional, RasmRhinoSlideMeasureAbsolute>(slide.measure).transform([across](bool absolute) { return Slide{.across = across, .absolute = absolute}; });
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

auto pick_edge(State& state, RasmRhinoEdgeSliderHandle slider, const ON_3dPoint& point, bool across) -> std::expected<RasmRhinoEdgeSliderPick, Refusal> {
    return state.edge_sliders.find(slider.handle).transform([&point, across](std::unique_ptr<EdgeSlider>& held) {
        return held->visit([&point, across](const auto& edge_slide) { return edge_slide.pick(point, across); });
    });
}

auto slide_edges(State& state, RasmRhinoEdgeSliderHandle slider, const RasmRhinoEdgeSlide& face, ON_Geometry& output) -> std::expected<void, Refusal> {
    return slide_of(face).and_then([&state, slider, &face, &output](const Slide& decoded) {
        return state.edge_sliders.find(slider.handle).and_then([&face, &output, decoded](std::unique_ptr<EdgeSlider>& held) {
            return held->visit([&face, &output, decoded](auto& edge_slide) { return edge_slide.slide(output, decoded.across, decoded.absolute, face.amount, face.smoothness); });
        });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_input_edge_slider_add(RasmRhinoSession* _Nonnull session,
                                                            const void* _Nonnull geometry,
                                                            const int32_t* _Nullable edges,
                                                            size_t edge_count,
                                                            const int32_t* _Nullable vertices,
                                                            size_t vertex_count,
                                                            double minimum_edge_length,
                                                            RasmRhinoEdgeSliderHandle* _Nonnull slider) noexcept {
    State& state = *session->input;
    const auto added =
        elements_of(edges, edge_count)
            .and_then([vertices, vertex_count](std::span<const int32_t> edge_indices) {
                return elements_of(vertices, vertex_count).and_then([edge_indices](std::span<const int32_t> vertex_indices) { return components_of(edge_indices, vertex_indices); });
            })
            .and_then([&state, geometry, minimum_edge_length](const Components& components) { return add_slider(state, *static_cast<const ON_Geometry*>(geometry), components, minimum_edge_length); });
    return status_of(added, *slider);
}

extern "C" RasmRhinoStatus rasm_rhino_input_edge_slider_pick(
    RasmRhinoSession* _Nonnull session, RasmRhinoEdgeSliderHandle slider, RasmRhinoPoint point, RasmRhinoSlideDirection direction, RasmRhinoEdgeSliderPick* _Nonnull pick) noexcept {
    State& state = *session->input;
    const auto picked = boolean_of<RasmRhinoSlideDirectionAlong, RasmRhinoSlideDirectionAcross>(direction).and_then(
        [&state, slider, point](bool across) { return pick_edge(state, slider, std::bit_cast<ON_3dPoint>(point), across); });
    return status_of(picked, *pick);
}

extern "C" RasmRhinoStatus rasm_rhino_input_edge_slider_slide(RasmRhinoSession* _Nonnull session, RasmRhinoEdgeSliderHandle slider, RasmRhinoEdgeSlide slide, void* _Nonnull geometry) noexcept {
    return status_of(slide_edges(*session->input, slider, slide, *static_cast<ON_Geometry*>(geometry)));
}

extern "C" RasmRhinoStatus rasm_rhino_input_edge_slider_remove(RasmRhinoSession* _Nonnull session, RasmRhinoEdgeSliderHandle slider) noexcept {
    return status_of(session->input->edge_sliders.remove(slider.handle));
}

}
