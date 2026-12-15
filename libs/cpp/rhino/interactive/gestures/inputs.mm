#include "rhino/interactive/gestures/inputs.h"

#import <AppKit/NSEvent.h>
#include <dispatch/dispatch.h>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <variant>

#include "rhino/interactive/gestures/constraints.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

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

namespace rhino::interactive::gestures {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::array constraint_flags{
    values::Row{.encoded = rasm_rhino_guide_flags_through_base, .decoded = rasm_rhino_drag_flags_through_base},
    values::Row{.encoded = rasm_rhino_guide_flags_projects_snaps, .decoded = rasm_rhino_drag_flags_projects_snaps},
    values::Row{.encoded = rasm_rhino_guide_flags_shaded_meshes, .decoded = rasm_rhino_drag_flags_shaded_meshes},
    values::Row{.encoded = rasm_rhino_guide_flags_off_object, .decoded = rasm_rhino_drag_flags_off_object}
};

// --- [MODELS] --------------------------------------------------------------------------

struct Kind_fields {
    rasm_rhino_getter_kind kind;
    std::uint32_t flags;
    bool points;
    bool tasks;
};

struct Elevator_reader : CRhinoGetPoint {
    using CRhinoGetPoint::InElevatorMode;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FIELDS]

constexpr std::array kind_fields{
    Kind_fields{
        .kind = rasm_rhino_getter_kind_point,
        .flags = rasm_rhino_guide_flags_through_base
                 | rasm_rhino_guide_flags_projects_snaps
                 | rasm_rhino_guide_flags_shaded_meshes
                 | rasm_rhino_guide_flags_immediate_timeout
                 | rasm_rhino_guide_flags_off_object,
        .points = true,
        .tasks = false
    },
    Kind_fields{.kind = rasm_rhino_getter_kind_object, .flags = rasm_rhino_guide_flags_immediate_timeout | rasm_rhino_guide_flags_ignores_history_dependents, .points = false, .tasks = false},
    Kind_fields{.kind = rasm_rhino_getter_kind_cancel, .flags = rasm_rhino_guide_flags_none, .points = false, .tasks = true}
};

static_assert(scene::indexed(kind_fields, &Kind_fields::kind));

auto fits(const rasm_rhino_getter_guide& guide, const Kind_fields& taken) -> std::expected<void, values::Rhino_error> {
    const bool points = guide.geometry != nullptr || guide.constraint != nullptr || guide.base_object != nullptr || guide.excluded != nullptr || guide.draw_bounds != nullptr
                        || guide.preview.units != nullptr || guide.preview.count != 0U;
    return values::require((std::to_underlying(guide.flags) & ~taken.flags) == 0U && (taken.points || !points) && (taken.tasks || guide.concurrent_tasks == 0), values::Rhino_error::mismatched);
}

auto time_out(CRhinoGet& getter, const rasm_rhino_getter_guide& guide) -> void {
    const auto timed = [&] { return magic_enum::enum_flags_test(guide.flags, rasm_rhino_guide_flags_immediate_timeout) ? std::optional<CRhinoGet&>{getter} : std::nullopt; };
    std::ranges::for_each(timed(), [](CRhinoGet& waiting) { waiting.SetImmediateTimeout(); });
}

// --- [POINTS]

auto settings_of(const rasm_rhino_getter_guide& guide) -> std::expected<Settings, values::Rhino_error> {
    return values::build_from(
        [&guide](Constraint constraint, std::optional<CRhinoObjRef> base_object, std::optional<CRhinoObjRef> excluded, std::optional<ON_BoundingBox> bounds) {
            return Settings{
                .constraint = std::move(constraint),
                .base_object = std::move(base_object),
                .excluded = std::move(excluded),
                .draw_bounds = bounds,
                .flags = values::held_flags(constraint_flags | std::views::transform([&guide](const auto& row) {
                    return values::Row{.encoded = row.decoded, .decoded = magic_enum::enum_flags_test(guide.flags, row.encoded)};
                }))
            };
        },
        values::borrowed(guide.constraint)
            .transform([&guide](const rasm_rhino_constraint& stated) {
                return constraint_of(stated,
                    [&guide] { return values::as<ON_Geometry>(guide.geometry).transform([](const ON_Geometry& lent) { return std::shared_ptr<const ON_Geometry>{std::shared_ptr<void>{}, &lent}; }); });
            })
            .value_or(std::expected<Constraint, values::Rhino_error>{}),
        values::borrowed(guide.base_object).transform(values::reference_of).value_or(std::expected<std::optional<CRhinoObjRef>, values::Rhino_error>{}),
        values::borrowed(guide.excluded)
            .transform([](const rasm_rhino_object& object) static {
                return values::reference_of({.object = object, .component = std::bit_cast<rasm_rhino_component_index>(ON_COMPONENT_INDEX::UnsetComponentIndex)});
            })
            .value_or(std::expected<std::optional<CRhinoObjRef>, values::Rhino_error>{}),
        bounds_of(values::borrowed(guide.draw_bounds)));
}

auto guide_point(CRhinoGetPoint& getter, const rasm_rhino_getter_guide& guide) -> std::expected<void, values::Rhino_error> {
    return values::build_from(
        [&](const Settings& settings, const ON_wString& preview) {
            return aid(settings, getter).transform([&] {
                getter.SetStringPreview(preview);
                time_out(getter, guide);
            });
        },
        settings_of(guide),
        values::wide_text(guide.preview));
}

// --- [OBJECTS]

auto guide_object(CRhinoGetObject& getter, const rasm_rhino_getter_guide& guide) -> std::expected<void, values::Rhino_error> {
    getter.EnableIgnoreHistoryDependents(magic_enum::enum_flags_test(guide.flags, rasm_rhino_guide_flags_ignores_history_dependents));
    time_out(getter, guide);
    return {};
}

// --- [WAITS]

auto guide_cancel(CRhinoGetCancel& getter, const rasm_rhino_getter_guide& guide) -> std::expected<void, values::Rhino_error> {
    return values::require(guide.concurrent_tasks >= 0, values::Rhino_error::out_of_range).transform([&] {
        const auto limit = [&guide] { return guide.concurrent_tasks > 0 ? std::optional{guide.concurrent_tasks} : std::nullopt; };
        std::ranges::for_each(limit(), [&getter](std::int32_t tasks) { getter.SetMaxConcurrentTasks(tasks); });
    });
}

// --- [KINDS]

template <typename Getter>
auto guided(void* getter, const rasm_rhino_getter_guide& guide, auto (*set)(Getter&, const rasm_rhino_getter_guide&)->std::expected<void, values::Rhino_error>)
    -> std::expected<void, values::Rhino_error> {
    return values::present(static_cast<Getter*>(getter), values::Rhino_error::invalid).and_then([&](Getter& held) {
        return fits(guide, kind_fields[guide.kind]).and_then([&] { return set(held, guide); });
    });
}

// --- [SNAPS]

auto snap_of(CRhinoGetPoint& getter) -> std::expected<rasm_rhino_snap, values::Rhino_error> {
    const CRhinoSnapEvent& event = getter.SnapEvent();
    ON_Line locked;
    int tab_mode{};
    const bool tab_locked = getter.GetTabModeSettings(&tab_mode, &locked) && tab_mode != 0 && locked.IsValid();
    ON_Line elevator;
    const bool elevating = (getter.*&Elevator_reader::InElevatorMode)(elevator) && elevator.IsValid();
    CRhinoObjRef picked;
    double edge_parameter{};
    const ON_BrepTrim* trim{};
    const auto edge = values::borrowed(getter.PointOnObject(picked) ? getter.PointOnEdge(&edge_parameter, trim) : nullptr);
    const auto line = [](const ON_Line& held) { return rasm_rhino_line{.from = std::bit_cast<rasm_rhino_point>(held.from), .to = std::bit_cast<rasm_rhino_point>(held.to)}; };
    return values::require(event.m_snap_mode != CRhinoAppSettings::os_none || event.m_bInferred || tab_locked || edge || elevating, values::Rhino_error::declined).transform([&] {
        return rasm_rhino_snap{
            .point = std::bit_cast<rasm_rhino_point>(event.m_snap___point),
            .near_point = std::bit_cast<rasm_rhino_point>(event.m_near_point),
            .on = values::component_of(event.m_objref),
            .across = values::component_of(event.m_second_objref),
            .edge =
                edge.transform([&picked](const ON_BrepEdge& held) {
                        return rasm_rhino_object_component{.object = values::component_of(picked).object, .component = std::bit_cast<rasm_rhino_component_index>(held.ComponentIndex())};
                    })
                    .value_or(rasm_rhino_object_component{}),
            .locked = tab_locked ? line(locked) : rasm_rhino_line{},
            .elevator = elevating ? line(elevator) : rasm_rhino_line{},
            .parameter = event.m_snap_t,
            .near_parameter = event.m_near_t,
            .edge_parameter = edge_parameter,
            .mode = static_cast<std::uint32_t>(event.m_snap_mode),
            .secondary = event.SecondarySnapModes(),
            .trim = edge.and_then([trim](const ON_BrepEdge&) { return values::borrowed(trim); }).transform([](const ON_BrepTrim& held) { return held.m_trim_index; }).value_or(-1),
            .added_point = event.m_snap_point_index,
            .smart_point = event.m_smart_point_index,
            .inference = static_cast<rasm_rhino_inference_flags>(event.m_type),
            .construction = event.m_bConstructionPointSnap,
            .inferred = event.m_bInferred,
            .tab_locked = tab_locked,
            .elevating = elevating,
            .reserved = {}
        };
    });
}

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
    -> std::expected<std::unique_ptr<rasm_rhino_edge_slider>, values::Rhino_error> {
    return values::require(has_components(source, edges, vertices), values::Rhino_error::out_of_range).and_then([&] {
        return values::build_from(
            [&source, minimum_edge_length](
                const ON_SimpleArray<std::int32_t>& edge_ids, const ON_SimpleArray<std::int32_t>& vertex_ids) -> std::expected<std::unique_ptr<rasm_rhino_edge_slider>, values::Rhino_error> {
                auto geometry = std::make_unique<const Geometry>(source);
                auto slider = std::make_unique<Slider>(*geometry, edge_ids, vertex_ids, minimum_edge_length);
                Geometry unmoved;
                return values::require(slider->Slide(unmoved, true, true, 0.0, 0.0), values::Rhino_error::declined).transform([&] {
                    return std::make_unique<rasm_rhino_edge_slider>(Edge_slider<Geometry, Slider>{.geometry = std::move(geometry), .slider = std::move(slider)});
                });
            },
            values::simple_array_of(edges),
            values::simple_array_of(vertices));
    });
}

auto create_slider(const ON_Geometry& geometry, std::span<const std::int32_t> edges, std::span<const std::int32_t> vertices, double minimum_edge_length)
    -> std::expected<std::unique_ptr<rasm_rhino_edge_slider>, values::Rhino_error> {
    return values::require((!edges.empty() || !vertices.empty()) && std::in_range<int>(edges.size()) && std::in_range<int>(vertices.size()), values::Rhino_error::out_of_range).and_then([&] {
        const ON_Mesh* const mesh = ON_Mesh::Cast(&geometry);
        const ON_SubD* const subd = ON_SubD::Cast(&geometry);
        return mesh != nullptr   ? create<RhinoMeshEdgeSlider>(*mesh, edges, vertices, minimum_edge_length)
               : subd != nullptr ? create<RhinoSubDEdgeSlider>(*subd, edges, vertices, minimum_edge_length)
                                 : std::unexpected{values::Rhino_error::mismatched};
    });
}

// --- [SLIDING]

auto slide_edges(rasm_rhino_edge_slider& slider, rasm_rhino_edge_slide slide) -> std::expected<std::unique_ptr<ON_Geometry>, values::Rhino_error> {
    return slider.held.visit([slide]<typename Geometry, typename Slider>(const Edge_slider<Geometry, Slider>& edge_slider) {
        return values::modify(std::make_unique<Geometry>(), [&](Geometry& slid) { return edge_slider.slider->Slide(slid, slide.across, slide.absolute, slide.amount, slide.smoothness); });
    });
}

auto track_edges(rasm_rhino_edge_slider& slider, const ON_3dPoint& point, rasm_rhino_edge_slide slide) -> std::expected<rasm_rhino_edge_slide_track, values::Rhino_error> {
    bool positive_direction{};
    double edge_length{};
    double offset{};
    const ON_3dPoint closest = slider.held.visit([&](const auto& held) { return held.slider->ClosestPickPoint(point, slide.across, positive_direction, edge_length, offset); });
    return values::require(closest.IsValid() && (slide.absolute || edge_length > 0.0), values::Rhino_error::declined)
        .and_then([&] { return values::valid(std::copysign(slide.absolute ? offset : offset / edge_length, positive_direction ? 1.0 : -1.0)); })
        .and_then([&](double amount) {
            const rasm_rhino_edge_slide tracked{.amount = amount, .smoothness = slide.smoothness, .across = slide.across, .absolute = slide.absolute, .reserved = {}};
            return slide_edges(slider, tracked).transform([&](std::unique_ptr<ON_Geometry> geometry) {
                return rasm_rhino_edge_slide_track{.point = std::bit_cast<rasm_rhino_point>(closest), .slide = tracked, .geometry = geometry.release()};
            });
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_getter_guide_set(void* getter, const rasm_rhino_getter_guide* guide) noexcept {
    return values::boundary(
        [getter](const rasm_rhino_getter_guide& stated) {
            return values::flag_set_of(stated.flags).and_then([&](rasm_rhino_guide_flags) {
                return values::visit_enumerator(stated.kind,
                    values::Overloaded{
                        [&](magic_enum::enum_constant<rasm_rhino_getter_kind_point>) { return guided(getter, stated, guide_point); },
                        [&](magic_enum::enum_constant<rasm_rhino_getter_kind_object>) { return guided(getter, stated, guide_object); },
                        [&](magic_enum::enum_constant<rasm_rhino_getter_kind_cancel>) { return guided(getter, stated, guide_cancel); }
                    });
            });
        },
        values::borrowed(guide));
}

extern "C" rasm_rhino_status rasm_rhino_number_option_add(void* getter, const rasm_rhino_number_option* option, int32_t* index) noexcept {
    return values::boundary(
        values::borrowed(index),
        [](CRhinoGet& held, const rasm_rhino_number_option& stated) {
            return values::build_from(
                [&](const ON_wString& english, const ON_wString& localized, double& value, rasm_rhino_number_format format) {
                    const int added =
                        held.AddCommandOptionNumber(CRhinoCommandOptionName{english.Array(), localized.Array()}, &value, nullptr, false, stated.range.t0, stated.range.t1, static_cast<int>(format));
                    return values::require(added > 0, values::Rhino_error::declined).transform([added] { return added; });
                },
                values::wide_text(stated.english),
                values::wide_text(stated.localized),
                values::present(stated.value, values::Rhino_error::invalid),
                values::enumerator_of(stated.format));
        },
        values::borrowed(static_cast<CRhinoGet*>(getter)),
        values::borrowed(option));
}

extern "C" rasm_rhino_status rasm_rhino_snap_read(void* getter, rasm_rhino_snap* snap) noexcept {
    return values::boundary(values::borrowed(snap), snap_of, values::borrowed(static_cast<CRhinoGetPoint*>(getter)));
}

extern "C" rasm_rhino_status rasm_rhino_held_keys_read(rasm_rhino_key_flags* keys) noexcept {
    return values::boundary(values::borrowed(keys), [] {
        constexpr auto down = [](int key) static { return (RhinoGetAsyncKeyState(key) & 0x8000) != 0; };
        return std::expected<rasm_rhino_key_flags, values::Rhino_error>{values::held_flags(std::array{
            values::Row{.encoded = rasm_rhino_key_flags_shift, .decoded = down(VK_SHIFT)},
            values::Row{.encoded = rasm_rhino_key_flags_command, .decoded = down(VK_CONTROL)},
            values::Row{.encoded = rasm_rhino_key_flags_option, .decoded = down(VK_MENU)},
            values::Row{.encoded = rasm_rhino_key_flags_control, .decoded = (NSEvent.modifierFlags & NSEventModifierFlagControl) != 0U},
            values::Row{.encoded = rasm_rhino_key_flags_escape, .decoded = down(VK_ESCAPE)},
            values::Row{.encoded = rasm_rhino_key_flags_left_button, .decoded = down(VK_LBUTTON)},
            values::Row{.encoded = rasm_rhino_key_flags_right_button, .decoded = down(VK_RBUTTON)},
            values::Row{.encoded = rasm_rhino_key_flags_middle_button, .decoded = down(VK_MBUTTON)}
        })};
    });
}

extern "C" rasm_rhino_status rasm_rhino_edge_slider_create(const void* geometry,
    const int32_t* _Nullable edges,
    size_t edge_count,
    const int32_t* _Nullable vertices,
    size_t vertex_count,
    double minimum_edge_length,
    rasm_rhino_edge_slider* _Nullable* _Nonnull slider) noexcept {
    return values::boundary(values::borrowed(slider), [geometry, edges, edge_count, vertices, vertex_count, minimum_edge_length] {
        return values::require(values::on_main_thread(), values::Rhino_error::declined).and_then([&] {
            return values::build_from(
                create_slider, values::as<ON_Geometry>(geometry), values::elements_of(edges, edge_count), values::elements_of(vertices, vertex_count), values::valid(minimum_edge_length));
        });
    });
}

extern "C" void rasm_rhino_edge_slider_destroy(rasm_rhino_edge_slider* _Nullable slider) noexcept {
    constexpr auto destroy = [](void* _Nullable address) static noexcept {
        values::contain([address] { const std::unique_ptr<rasm_rhino_edge_slider> adopted{static_cast<rasm_rhino_edge_slider*>(address)}; });
    };
    slider == nullptr || values::on_main_thread() ? destroy(slider) : dispatch_async_f(dispatch_get_main_queue(), slider, destroy);
}

extern "C" rasm_rhino_status rasm_rhino_edge_slider_track(rasm_rhino_edge_slider* slider, rasm_rhino_point point, rasm_rhino_edge_slide slide, rasm_rhino_edge_slide_track* track) noexcept {
    return values::boundary(values::borrowed(track), [&] {
        return values::require(values::on_main_thread(), values::Rhino_error::declined).and_then([&] {
            return values::build_from([slide](rasm_rhino_edge_slider& held, const ON_3dPoint& at, double) { return track_edges(held, at, slide); },
                values::present(slider, values::Rhino_error::invalid),
                values::point_of(point),
                values::valid(slide.smoothness));
        });
    });
}

extern "C" rasm_rhino_status rasm_rhino_edge_slider_apply(rasm_rhino_edge_slider* slider, rasm_rhino_edge_slide slide, void* _Nullable* _Nonnull slid) noexcept {
    return values::boundary(values::borrowed(slid), [&] {
        return values::require(values::on_main_thread(), values::Rhino_error::declined).and_then([&] {
            return values::build_from([slide](rasm_rhino_edge_slider& held, double, double) { return slide_edges(held, slide); },
                values::present(slider, values::Rhino_error::invalid),
                values::valid(slide.amount),
                values::valid(slide.smoothness));
        });
    });
}

}
