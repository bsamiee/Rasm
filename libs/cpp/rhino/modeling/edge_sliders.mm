#include <algorithm>
#include <bit>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <span>
#include <utility>
#include <variant>

#include "rhino/modeling/modeling.h"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/status.hpp"

// --- [SERVICES] ------------------------------------------------------------------------

namespace {

template <typename Geometry, typename Slider>
struct EdgeSlider {
    std::unique_ptr<const Geometry> geometry;
    std::unique_ptr<Slider> slider;
};

}

struct RasmRhinoEdgeSlider {
    std::variant<EdgeSlider<ON_Mesh, RhinoMeshEdgeSlider>, EdgeSlider<ON_SubD, RhinoSubDEdgeSlider>> held;
};

namespace rasm::rhino::modeling {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CREATION]

auto has_components(const ON_Mesh& mesh, std::span<const std::int32_t> edges, std::span<const std::int32_t> vertices) -> bool {
    const ON_MeshTopology& topology = mesh.Topology();
    const auto below = [](int count) { return [count](std::int32_t index) { return index >= 0 && index < count; }; };
    return std::ranges::all_of(edges, below(topology.TopEdgeCount())) && std::ranges::all_of(vertices, below(topology.TopVertexCount()));
}

auto has_components(const ON_SubD& subd, std::span<const std::int32_t> edges, std::span<const std::int32_t> vertices) -> bool {
    return std::ranges::all_of(edges, [&subd](std::int32_t id) { return subd.EdgeFromId(static_cast<std::uint32_t>(id)) != nullptr; })
           && std::ranges::all_of(vertices, [&subd](std::int32_t id) { return subd.VertexFromId(static_cast<std::uint32_t>(id)) != nullptr; });
}

template <typename Slider, typename Geometry>
auto create(const Geometry& source, std::span<const std::int32_t> edges, std::span<const std::int32_t> vertices, double minimum_edge_length)
    -> std::expected<std::unique_ptr<RasmRhinoEdgeSlider>, Refusal> {
    auto geometry = std::make_unique<const Geometry>(source);
    if (!has_components(*geometry, edges, vertices)) {
        return std::unexpected{Refusal::Outside};
    }
    auto slider = std::make_unique<Slider>(*geometry, simple_array_of(edges), simple_array_of(vertices), minimum_edge_length);
    if (Geometry unmoved; !slider->Slide(unmoved, true, true, 0.0, 0.0)) {
        return std::unexpected{Refusal::Declined};
    }
    return std::make_unique<RasmRhinoEdgeSlider>(EdgeSlider<Geometry, Slider>{.geometry = std::move(geometry), .slider = std::move(slider)});
}

auto create_slider(const ON_Geometry& geometry, std::span<const std::int32_t> edges, std::span<const std::int32_t> vertices, double minimum_edge_length)
    -> std::expected<std::unique_ptr<RasmRhinoEdgeSlider>, Refusal> {
    if ((edges.empty() && vertices.empty()) || !std::in_range<int>(edges.size()) || !std::in_range<int>(vertices.size())) {
        return std::unexpected{Refusal::Outside};
    }
    const ON_Mesh* const mesh = ON_Mesh::Cast(&geometry);
    const ON_SubD* const subd = ON_SubD::Cast(&geometry);
    return mesh != nullptr   ? create<RhinoMeshEdgeSlider>(*mesh, edges, vertices, minimum_edge_length)
           : subd != nullptr ? create<RhinoSubDEdgeSlider>(*subd, edges, vertices, minimum_edge_length)
                             : std::unexpected{Refusal::Mismatched};
}

// --- [SLIDING]

auto number_of(double value) -> std::expected<double, Refusal> { return ON_IsValid(value) ? std::expected<double, Refusal>{value} : std::unexpected{Refusal::Invalid}; }

auto read_pick(const RasmRhinoEdgeSlider& slider, const ON_3dPoint& point, bool across) -> std::expected<RasmRhinoEdgeSliderPick, Refusal> {
    return slider.held.visit([&point, across](const auto& edge_slider) -> std::expected<RasmRhinoEdgeSliderPick, Refusal> {
        bool positive_side{};
        double edge_length{};
        double offset{};
        const ON_3dPoint closest = edge_slider.slider->ClosestPickPoint(point, across, positive_side, edge_length, offset);
        return closest.IsValid() ? std::expected<RasmRhinoEdgeSliderPick, Refusal>{RasmRhinoEdgeSliderPick{
                                       .point = std::bit_cast<RasmRhinoPoint>(closest),
                                       .edge_length = edge_length,
                                       .offset = offset,
                                       .side = positive_side ? RasmRhinoSlideSidePositive : RasmRhinoSlideSideNegative,
                                   }}
                                 : std::unexpected{Refusal::Declined};
    });
}

auto slide_edges(RasmRhinoEdgeSlider& slider, ON_Geometry& output, bool across, bool absolute, double amount, double smoothness) -> std::expected<void, Refusal> {
    return slider.held.visit([&output, across, absolute, amount, smoothness]<typename Geometry, typename Slider>(const EdgeSlider<Geometry, Slider>& edge_slider) -> std::expected<void, Refusal> {
        Geometry* const target = Geometry::Cast(&output);
        return target == nullptr                                                          ? std::unexpected{Refusal::Mismatched}
               : edge_slider.slider->Slide(*target, across, absolute, amount, smoothness) ? std::expected<void, Refusal>{}
                                                                                          : std::unexpected{Refusal::Declined};
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_modeling_edge_slider_create(const void* _Nonnull geometry,
                                                                  const int32_t* _Nullable edges,
                                                                  size_t edge_count,
                                                                  const int32_t* _Nullable vertices,
                                                                  size_t vertex_count,
                                                                  double minimum_edge_length,
                                                                  RasmRhinoEdgeSlider* _Nullable* _Nonnull slider) noexcept {
    return status_of(
        build_from(
            std::bind_front(create_slider, std::cref(*static_cast<const ON_Geometry*>(geometry))), elements_of(edges, edge_count), elements_of(vertices, vertex_count), number_of(minimum_edge_length))
            .and_then(std::identity{}),
        *slider);
}

extern "C" void rasm_rhino_modeling_edge_slider_destroy(RasmRhinoEdgeSlider* _Nonnull slider) noexcept { const std::unique_ptr<RasmRhinoEdgeSlider> adopted{slider}; }

extern "C" RasmRhinoStatus
rasm_rhino_modeling_edge_slider_pick_read(const RasmRhinoEdgeSlider* _Nonnull slider, RasmRhinoPoint point, RasmRhinoSlideDirection direction, RasmRhinoEdgeSliderPick* _Nonnull pick) noexcept {
    return status_of(
        build_from(std::bind_front(read_pick, std::cref(*slider)), point_of(point), boolean_of<RasmRhinoSlideDirectionAlong, RasmRhinoSlideDirectionAcross>(direction)).and_then(std::identity{}),
        *pick);
}

extern "C" RasmRhinoStatus rasm_rhino_modeling_edge_slider_slide(RasmRhinoEdgeSlider* _Nonnull slider, RasmRhinoEdgeSlide slide, void* _Nonnull geometry) noexcept {
    return status_of(build_from(std::bind_front(slide_edges, std::ref(*slider), std::ref(*static_cast<ON_Geometry*>(geometry))),
                                boolean_of<RasmRhinoSlideDirectionAlong, RasmRhinoSlideDirectionAcross>(slide.direction),
                                boolean_of<RasmRhinoSlideMeasureProportional, RasmRhinoSlideMeasureAbsolute>(slide.measure),
                                number_of(slide.amount),
                                number_of(slide.smoothness))
                         .and_then(std::identity{}));
}

}
