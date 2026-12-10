#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <algorithm>
#include <bit>
#include <cmath>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <span>
#include <utility>
#include <variant>

#include "rhino/modeling/modeling.h"
#include "rhino/runtime/boundary.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/status.hpp"

// --- [SERVICES] ------------------------------------------------------------------------

namespace {

template <typename Geometry, typename Slider>
struct Edge_slider {
    std::unique_ptr<const Geometry> geometry;
    std::unique_ptr<Slider> slider;
};

}

struct rasm_rhino_edge_slider {
    std::variant<Edge_slider<ON_Mesh, RhinoMeshEdgeSlider>, Edge_slider<ON_SubD, RhinoSubDEdgeSlider>> held;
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
    -> std::expected<std::unique_ptr<rasm_rhino_edge_slider>, Refusal> {
    auto geometry = std::make_unique<const Geometry>(source);
    if (!has_components(*geometry, edges, vertices)) {
        return std::unexpected{Refusal::out_of_range};
    }
    return build_from(
        [&geometry, minimum_edge_length](const ON_SimpleArray<std::int32_t>& edge_ids,
                                         const ON_SimpleArray<std::int32_t>& vertex_ids) -> std::expected<std::unique_ptr<rasm_rhino_edge_slider>, Refusal> {
            auto slider = std::make_unique<Slider>(*geometry, edge_ids, vertex_ids, minimum_edge_length);
            if (Geometry unmoved; !slider->Slide(unmoved, true, true, 0.0, 0.0)) {
                return std::unexpected{Refusal::declined};
            }
            return std::make_unique<rasm_rhino_edge_slider>(Edge_slider<Geometry, Slider>{.geometry = std::move(geometry), .slider = std::move(slider)});
        },
        simple_array_of(edges),
        simple_array_of(vertices));
}

auto create_slider(const ON_Geometry& geometry, std::span<const std::int32_t> edges, std::span<const std::int32_t> vertices, double minimum_edge_length)
    -> std::expected<std::unique_ptr<rasm_rhino_edge_slider>, Refusal> {
    if ((edges.empty() && vertices.empty()) || !std::in_range<int>(edges.size()) || !std::in_range<int>(vertices.size())) {
        return std::unexpected{Refusal::out_of_range};
    }
    const ON_Mesh* const mesh = ON_Mesh::Cast(&geometry);
    const ON_SubD* const subd = ON_SubD::Cast(&geometry);
    return mesh != nullptr   ? create<RhinoMeshEdgeSlider>(*mesh, edges, vertices, minimum_edge_length)
           : subd != nullptr ? create<RhinoSubDEdgeSlider>(*subd, edges, vertices, minimum_edge_length)
                             : std::unexpected{Refusal::mismatched};
}

// --- [SLIDING]

auto read_pick(const rasm_rhino_edge_slider& slider, bool across, bool absolute, const ON_3dPoint& point) -> std::expected<rasm_rhino_edge_slider_pick, Refusal> {
    bool positive_direction{};
    double edge_length{};
    double offset{};
    const ON_3dPoint closest = slider.held.visit([&](const auto& edge_slider) { return edge_slider.slider->ClosestPickPoint(point, across, positive_direction, edge_length, offset); });
    return require(closest.IsValid() && (absolute || edge_length > 0.0), Refusal::declined).transform([&] {
        return rasm_rhino_edge_slider_pick{.point = std::bit_cast<rasm_rhino_point>(closest), .amount = std::copysign(absolute ? offset : offset / edge_length, positive_direction ? 1.0 : -1.0)};
    });
}

auto slide_edges(rasm_rhino_edge_slider& slider, bool across, bool absolute, double amount, double smoothness) -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    return slider.held.visit([across, absolute, amount, smoothness]<typename Geometry, typename Slider>(const Edge_slider<Geometry, Slider>& edge_slider) {
        return modify(std::make_unique<Geometry>(),
                      [&edge_slider, across, absolute, amount, smoothness](Geometry& slid) { return edge_slider.slider->Slide(slid, across, absolute, amount, smoothness); });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_modeling_edge_slider_create(const void* geometry,
                                                                    const int32_t* _Nullable edges,
                                                                    size_t edge_count,
                                                                    const int32_t* _Nullable vertices,
                                                                    size_t vertex_count,
                                                                    double minimum_edge_length,
                                                                    rasm_rhino_edge_slider* _Nullable* _Nonnull slider) noexcept {
    return boundary(borrowed(slider), [geometry, edges, edge_count, vertices, vertex_count, minimum_edge_length] {
        return build_from(create_slider, geometry_of<ON_Geometry>(geometry), elements_of(edges, edge_count), elements_of(vertices, vertex_count), valid(minimum_edge_length));
    });
}

extern "C" void rasm_rhino_modeling_edge_slider_destroy(rasm_rhino_edge_slider* slider) noexcept {
    void_boundary([slider] { const std::unique_ptr<rasm_rhino_edge_slider> adopted{slider}; });
}

extern "C" rasm_rhino_status
rasm_rhino_modeling_edge_slider_pick_read(const rasm_rhino_edge_slider* slider, rasm_rhino_point point, bool across, bool absolute, rasm_rhino_edge_slider_pick* pick) noexcept {
    return boundary(borrowed(pick), [slider, point, across, absolute] -> std::expected<rasm_rhino_edge_slider_pick, Refusal> {
        if (slider == nullptr) {
            return std::unexpected{Refusal::invalid};
        }
        return point_of(point).and_then(std::bind_front(read_pick, std::cref(*slider), across, absolute));
    });
}

extern "C" rasm_rhino_status
rasm_rhino_modeling_edge_slider_slide(rasm_rhino_edge_slider* slider, bool across, bool absolute, double amount, double smoothness, void* _Nullable* _Nonnull slid) noexcept {
    return boundary(borrowed(slid), [slider, across, absolute, amount, smoothness] -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
        if (slider == nullptr) {
            return std::unexpected{Refusal::invalid};
        }
        return build_from(std::bind_front(slide_edges, std::ref(*slider), across, absolute), valid(amount), valid(smoothness));
    });
}

}
