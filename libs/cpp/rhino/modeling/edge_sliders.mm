#include <dispatch/dispatch.h>
#include <pthread.h>

#include <algorithm>
#include <bit>
#include <cmath>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <ranges>
#include <span>
#include <utility>
#include <variant>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/core/status.hpp"
#include "rhino/modeling/modeling.h"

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

auto slider_thread() noexcept -> std::expected<void, Refusal> { return require(pthread_main_np() != 0, Refusal::declined); }

// --- [CREATION]

auto has_components(const ON_Mesh& mesh, std::span<const std::int32_t> edges, std::span<const std::int32_t> vertices) -> bool {
    const ON_MeshTopology& topology = mesh.Topology();
    const auto below = [](int count) { return [count](std::int32_t index) { return index >= 0 && index < count; }; };
    return std::ranges::all_of(edges, below(topology.TopEdgeCount())) && std::ranges::all_of(vertices, below(topology.TopVertexCount()));
}

auto has_components(const ON_SubD& subd, std::span<const std::int32_t> edges, std::span<const std::int32_t> vertices) -> bool {
    return std::ranges::all_of(edges, [&subd](std::int32_t id) { return std::in_range<std::uint32_t>(id) && subd.EdgeFromId(static_cast<std::uint32_t>(id)) != nullptr; })
           && std::ranges::all_of(vertices, [&subd](std::int32_t id) { return std::in_range<std::uint32_t>(id) && subd.VertexFromId(static_cast<std::uint32_t>(id)) != nullptr; });
}

template <typename Slider, typename Geometry>
auto create(const Geometry& source, std::span<const std::int32_t> edges, std::span<const std::int32_t> vertices, double minimum_edge_length)
    -> std::expected<std::unique_ptr<rasm_rhino_edge_slider>, Refusal> {
    return require(has_components(source, edges, vertices), Refusal::out_of_range).and_then([&] {
        return build_from(
            [&source, minimum_edge_length](
                const ON_SimpleArray<std::int32_t>& edge_ids, const ON_SimpleArray<std::int32_t>& vertex_ids) -> std::expected<std::unique_ptr<rasm_rhino_edge_slider>, Refusal> {
                auto geometry = std::make_unique<const Geometry>(source);
                auto slider = std::make_unique<Slider>(*geometry, edge_ids, vertex_ids, minimum_edge_length);
                Geometry unmoved;
                return require(slider->Slide(unmoved, true, true, 0.0, 0.0), Refusal::declined).transform([&] {
                    return std::make_unique<rasm_rhino_edge_slider>(Edge_slider<Geometry, Slider>{.geometry = std::move(geometry), .slider = std::move(slider)});
                });
            },
            simple_array_of(edges),
            simple_array_of(vertices));
    });
}

auto create_slider(const ON_Geometry& geometry, std::span<const std::int32_t> edges, std::span<const std::int32_t> vertices, double minimum_edge_length)
    -> std::expected<std::unique_ptr<rasm_rhino_edge_slider>, Refusal> {
    return require((!edges.empty() || !vertices.empty()) && std::in_range<int>(edges.size()) && std::in_range<int>(vertices.size()), Refusal::out_of_range).and_then([&] {
        const ON_Mesh* const mesh = ON_Mesh::Cast(&geometry);
        const ON_SubD* const subd = ON_SubD::Cast(&geometry);
        return mesh != nullptr   ? create<RhinoMeshEdgeSlider>(*mesh, edges, vertices, minimum_edge_length)
               : subd != nullptr ? create<RhinoSubDEdgeSlider>(*subd, edges, vertices, minimum_edge_length)
                                 : std::unexpected{Refusal::mismatched};
    });
}

// --- [SLIDING]

auto slide_edges(rasm_rhino_edge_slider& slider, rasm_rhino_edge_slide slide) -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    return slider.held.visit([slide]<typename Geometry, typename Slider>(const Edge_slider<Geometry, Slider>& edge_slider) {
        return modify(std::make_unique<Geometry>(), [&](Geometry& slid) { return edge_slider.slider->Slide(slid, slide.across, slide.absolute, slide.amount, slide.smoothness); });
    });
}

auto track_edges(rasm_rhino_edge_slider& slider, const ON_3dPoint& point, rasm_rhino_edge_slide slide) -> std::expected<rasm_rhino_edge_slider_track_result, Refusal> {
    bool positive_direction{};
    double edge_length{};
    double offset{};
    const ON_3dPoint closest = slider.held.visit([&](const auto& held) { return held.slider->ClosestPickPoint(point, slide.across, positive_direction, edge_length, offset); });
    return require(closest.IsValid() && (slide.absolute || edge_length > 0.0), Refusal::declined)
        .and_then([&] { return valid(std::copysign(slide.absolute ? offset : offset / edge_length, positive_direction ? 1.0 : -1.0)); })
        .and_then([&](double amount) {
            const rasm_rhino_edge_slide tracked{.amount = amount, .smoothness = slide.smoothness, .across = slide.across, .absolute = slide.absolute, .reserved = {}};
            return slide_edges(slider, tracked).transform([&](std::unique_ptr<ON_Geometry> geometry) {
                return rasm_rhino_edge_slider_track_result{.point = std::bit_cast<rasm_rhino_point>(closest), .slide = tracked, .geometry = geometry.release()};
            });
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
        return slider_thread().and_then(
            [&] { return build_from(create_slider, geometry_of<ON_Geometry>(geometry), elements_of(edges, edge_count), elements_of(vertices, vertex_count), valid(minimum_edge_length)); });
    });
}

extern "C" void rasm_rhino_modeling_edge_slider_destroy(rasm_rhino_edge_slider* _Nullable slider) noexcept {
    constexpr auto destroy = [](void* _Nullable address) static noexcept {
        contain([address] { const std::unique_ptr<rasm_rhino_edge_slider> adopted{static_cast<rasm_rhino_edge_slider*>(address)}; });
    };
    slider == nullptr || pthread_main_np() != 0 ? destroy(slider) : dispatch_async_f(dispatch_get_main_queue(), slider, destroy);
}

extern "C" rasm_rhino_status rasm_rhino_modeling_edge_slider_track(
    rasm_rhino_edge_slider* slider, rasm_rhino_point point, rasm_rhino_edge_slide slide, rasm_rhino_edge_slider_track_result* tracked) noexcept {
    return boundary(borrowed(tracked), [&] {
        return slider_thread().and_then([&] {
            return build_from([slide](rasm_rhino_edge_slider& held, const ON_3dPoint& at, double) { return track_edges(held, at, slide); },
                present(slider, Refusal::invalid),
                point_of(point),
                valid(slide.smoothness));
        });
    });
}

extern "C" rasm_rhino_status rasm_rhino_modeling_edge_slider_slide(rasm_rhino_edge_slider* slider, rasm_rhino_edge_slide slide, void* _Nullable* _Nonnull slid) noexcept {
    return boundary(borrowed(slid), [&] {
        return slider_thread().and_then([&] {
            return build_from(
                [slide](rasm_rhino_edge_slider& held, double, double) { return slide_edges(held, slide); }, present(slider, Refusal::invalid), valid(slide.amount), valid(slide.smoothness));
        });
    });
}

}
