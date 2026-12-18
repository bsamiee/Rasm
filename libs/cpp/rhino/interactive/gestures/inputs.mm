#include "rhino/interactive/gestures/inputs.h"

#import <AppKit/NSEvent.h>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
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
#include "rhino/interactive/gestures/transforms.hpp"
#include "rhino/interactive/hosts/attachments.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/geometry.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"

// --- [SERVICES] ------------------------------------------------------------------------

namespace {

template <typename Geometry, typename Slider>
struct Edge_slider {
    std::unique_ptr<const Geometry> geometry;
    std::unique_ptr<Slider> slider;
};

}

struct rhino_edge_slider {
    std::variant<Edge_slider<ON_Mesh, RhinoMeshEdgeSlider>, Edge_slider<ON_SubD, RhinoSubDEdgeSlider>> held;
};

namespace rhino::interactive::gestures {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::array constraint_flags{
    values::Row{.encoded = rhino_guide_flags_through_base, .decoded = rhino_drag_flags_through_base},
    values::Row{.encoded = rhino_guide_flags_projects_snaps, .decoded = rhino_drag_flags_projects_snaps},
    values::Row{.encoded = rhino_guide_flags_shaded_meshes, .decoded = rhino_drag_flags_shaded_meshes},
    values::Row{.encoded = rhino_guide_flags_off_object, .decoded = rhino_drag_flags_off_object}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FIELDS]

template <typename Getter>
auto fits(const rhino_getter_guide& guide) -> std::expected<void, values::Rhino_error> {
    constexpr bool point = std::same_as<Getter, CRhinoGetPoint>;
    constexpr std::uint32_t permitted =
        point ? rhino_guide_flags_through_base | rhino_guide_flags_projects_snaps | rhino_guide_flags_shaded_meshes | rhino_guide_flags_immediate_timeout | rhino_guide_flags_off_object
              : rhino_guide_flags_immediate_timeout | rhino_guide_flags_ignores_history_dependents;
    const bool geometry = guide.geometry != nullptr || guide.constraint != nullptr || guide.base_object != nullptr || guide.excluded != nullptr || guide.draw_bounds != nullptr
                          || guide.preview.units != nullptr || guide.preview.count != 0U;
    return values::require((std::to_underlying(guide.flags) & ~permitted) == 0U && (point || !geometry), values::Rhino_error::mismatched);
}

auto time_out(CRhinoGet& getter, rhino_guide_flags flags) -> void {
    constexpr auto keep = [] static noexcept {};
    magic_enum::enum_flags_test(flags, rhino_guide_flags_immediate_timeout) ? getter.SetImmediateTimeout() : keep();
}

// --- [POINTS]

auto settings_of(const rhino_getter_guide& guide) -> std::expected<Settings, values::Rhino_error> {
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
            .transform([&guide](const rhino_constraint& stated) {
                return constraint_of(stated,
                    [&guide] { return values::as<ON_Geometry>(guide.geometry).transform([](const ON_Geometry& lent) { return std::shared_ptr<const ON_Geometry>{std::shared_ptr<void>{}, &lent}; }); });
            })
            .value_or(std::expected<Constraint, values::Rhino_error>{}),
        values::borrowed(guide.base_object).transform(values::reference_of).value_or(std::expected<std::optional<CRhinoObjRef>, values::Rhino_error>{}),
        values::borrowed(guide.excluded)
            .transform(
                [](const rhino_object& object) static { return values::reference_of({.object = object, .component = std::bit_cast<rhino_component_index>(ON_COMPONENT_INDEX::UnsetComponentIndex)}); })
            .value_or(std::expected<std::optional<CRhinoObjRef>, values::Rhino_error>{}),
        bounds_of(values::borrowed(guide.draw_bounds)));
}

auto guide_point(CRhinoGetPoint& getter, const rhino_getter_guide& guide) -> std::expected<void, values::Rhino_error> {
    return values::build_from(
        [&](const Settings& settings, const ON_wString& preview) {
            return aid(settings, getter).transform([&] {
                getter.SetStringPreview(preview);
                time_out(getter, guide.flags);
            });
        },
        settings_of(guide),
        values::terminated_text(guide.preview));
}

// --- [OBJECTS]

auto guide_object(CRhinoGetObject& getter, const rhino_getter_guide& guide) -> std::expected<void, values::Rhino_error> {
    getter.EnableIgnoreHistoryDependents(magic_enum::enum_flags_test(guide.flags, rhino_guide_flags_ignores_history_dependents));
    time_out(getter, guide.flags);
    return {};
}

// --- [SNAPS]

struct Snap_edge {
    double parameter;
    int trim;
    rhino_object_component reference;
};

auto edge_of(const CRhinoObjRef& reference, std::optional<const ON_BrepEdge&> edge, double parameter, std::optional<const ON_BrepTrim&> trim) -> std::optional<Snap_edge> {
    return edge.transform([&](const ON_BrepEdge& held) {
        return Snap_edge{
            .parameter = parameter,
            .trim = trim.transform(&ON_BrepTrim::m_trim_index).value_or(-1),
            .reference = {.object = values::component_of(reference).object, .component = std::bit_cast<rhino_component_index>(held.ComponentIndex())}
        };
    });
}

auto snap_of(const CRhinoSnapEvent& event, const ON_3dPoint& resolved, std::optional<ON_Line> locked = {}, std::optional<ON_Line> elevator = {}, std::optional<Snap_edge> accepted = {})
    -> std::expected<rhino_snap, values::Rhino_error> {
    const auto line = [](const ON_Line& held) { return rhino_line{.from = std::bit_cast<rhino_point>(held.from), .to = std::bit_cast<rhino_point>(held.to)}; };
    const bool snapped = event.m_snap_mode != CRhinoAppSettings::os_none || event.m_bInferred || event.m_bConstructionPointSnap;
    const auto edge =
        accepted.or_else([&] { return snapped ? edge_of(event.m_objref, values::borrowed(event.m_objref.Edge()), event.m_snap_t, values::borrowed(event.m_objref.Trim())) : std::nullopt; });
    return values::require(snapped || locked || edge || elevator, values::Rhino_error::declined).transform([&] {
        return rhino_snap{
            .point = std::bit_cast<rhino_point>(snapped ? event.m_snap___point : ON_3dPoint::UnsetPoint),
            .resolved = std::bit_cast<rhino_point>(resolved),
            .near_point = std::bit_cast<rhino_point>(snapped ? event.m_near_point : ON_3dPoint::UnsetPoint),
            .on = snapped ? values::component_of(event.m_objref) : rhino_object_component{},
            .across = snapped ? values::component_of(event.m_second_objref) : rhino_object_component{},
            .edge = edge.transform(&Snap_edge::reference).value_or(rhino_object_component{}),
            .reserved0 = 0U,
            .locked = locked.transform(line).value_or(rhino_line{}),
            .elevator = elevator.transform(line).value_or(rhino_line{}),
            .parameter = snapped ? event.m_snap_t : ON_UNSET_VALUE,
            .near_parameter = snapped ? event.m_near_t : ON_UNSET_VALUE,
            .edge_parameter = edge.transform(&Snap_edge::parameter).value_or(ON_UNSET_VALUE),
            .depth = snapped ? event.m_snap_depth : ON_UNSET_VALUE,
            .distance = snapped ? event.m_snap_distance : ON_UNSET_VALUE,
            .near_depth = snapped ? event.m_near_depth : ON_UNSET_VALUE,
            .near_distance = snapped ? event.m_near_distance : ON_UNSET_VALUE,
            .mode = static_cast<std::uint32_t>(event.m_snap_mode),
            .secondary = snapped ? event.SecondarySnapModes() : 0U,
            .trim = edge.transform(&Snap_edge::trim).value_or(-1),
            .added_point = snapped ? event.m_snap_point_index : -1,
            .smart_point = event.m_bInferred ? event.m_smart_point_index : -1,
            .inference = event.m_bInferred ? static_cast<rhino_inference_flags>(event.m_type) : rhino_inference_flags_none,
            .construction = event.m_bConstructionPointSnap,
            .inferred = event.m_bInferred,
            .tab_locked = locked.has_value(),
            .elevating = elevator.has_value(),
            .reserved1 = {}
        };
    });
}

auto snap_of(CRhinoGetPoint& getter, const ON_3dPoint& resolved) -> std::expected<rhino_snap, values::Rhino_error> {
    ON_Line line;
    int tab_mode{};
    const auto locked = getter.GetTabModeSettings(&tab_mode, &line) && tab_mode != 0 && line.IsValid() ? std::optional{line} : std::nullopt;
    const auto accepted = [&] {
        CRhinoObjRef reference;
        double parameter = ON_UNSET_VALUE;
        const ON_BrepTrim* trim{};
        const auto edge = getter.PointOnObject(reference) != 0 ? values::borrowed(getter.PointOnEdge(&parameter, trim)) : std::nullopt;
        return edge_of(reference, edge, parameter, values::borrowed(trim));
    };
    return snap_of(getter.SnapEvent(), resolved, locked, Defined_drag::elevator_of(getter), getter.Result() == CRhinoGet::point ? accepted() : std::nullopt);
}

// --- [KEYBOARD]

auto view_focus(const CRhinoDoc& document) -> hosts::Focused_input;

template <auto HasFocus, auto Composition>
struct Keyboard {
    friend auto view_focus(const CRhinoDoc& document) -> hosts::Focused_input {
        ON_SimpleArray<unsigned int> views;
        const auto count = CRhinoView::GetViewList(document.RuntimeSerialNumber(), views);
        const auto serials = views | std::views::take(count);
        const auto found = std::ranges::find_if(serials, HasFocus);
        const auto entering = [](unsigned int serial) static {
            std::array<int, 5> state{};
            return Composition(serial, state[0], state[1], state[2], state[3], state[4]);
        };
        return found == std::ranges::end(serials) ? hosts::Focused_input{.focused = false, .entering = false} : hosts::Focused_input{.focused = true, .entering = entering(*found)};
    }
};

template struct Keyboard<&CRhinoUserInterfaceObject::HasKeyboardFocusObject, &CRhinoUserInterfaceObject::GetCompositionStateHandler>;

auto input_state(const CRhinoDoc& document) -> rhino_input_state_flags {
    const auto& app = RhinoApp();
    const bool command = document.InCommand() > 0;
    ON_wString prompt;
    const bool reading = document.InGet() != nullptr;
    [[clang::no_destroy]] static std::optional<ON_wString> idle;
    const bool displayed = !reading && app.ActiveDoc() == &document && app.GetCommandPrompt(prompt);
    idle = std::move(idle).or_else([&] { return displayed && !command ? std::optional{prompt} : std::nullopt; });
    const bool prompted = reading || (displayed && !idle.transform([&](const ON_wString& base) { return prompt.EqualOrdinal(base, false); }).value_or(prompt.IsEmpty()));
    const std::optional<hosts::Focused_input> tracked = hosts::focused_input(document.RuntimeSerialNumber());
    const hosts::Focused_input focus = tracked ? *tracked : view_focus(document);
    return values::held_flags(std::to_array<values::Row<rhino_input_state_flags, bool>>(
        {{.encoded = rhino_input_state_flags_in_command, .decoded = command},
            {.encoded = rhino_input_state_flags_prompt_active, .decoded = prompted},
            {.encoded = rhino_input_state_flags_overlay_focused, .decoded = focus.focused},
            {.encoded = rhino_input_state_flags_overlay_entering, .decoded = focus.entering}}));
}

// --- [CREATION]

auto has_components(const ON_Mesh& mesh, std::span<const std::int32_t> edges, std::span<const std::int32_t> vertices) -> bool {
    const ON_MeshTopology& topology = mesh.Topology();
    const auto below = [](int count) { return [count](std::int32_t index) { return index >= 0 && index < count; }; };
    return std::ranges::all_of(edges, below(topology.TopEdgeCount())) && std::ranges::all_of(vertices, below(topology.TopVertexCount()));
}

auto has_components(const ON_SubD& subd, std::span<const std::int32_t> edges, std::span<const std::int32_t> vertices) -> bool {
    return std::ranges::all_of(edges, [&subd](std::int32_t id) { return id > 0 && subd.EdgeFromId(static_cast<std::uint32_t>(id)) != nullptr; })
           && std::ranges::all_of(vertices, [&subd](std::int32_t id) { return id > 0 && subd.VertexFromId(static_cast<std::uint32_t>(id)) != nullptr; });
}

template <typename Slider, typename Geometry>
auto create(const Geometry& source, std::span<const std::int32_t> edges, std::span<const std::int32_t> vertices, double minimum_edge_length)
    -> std::expected<std::unique_ptr<rhino_edge_slider>, values::Rhino_error> {
    return values::require(has_components(source, edges, vertices), values::Rhino_error::out_of_range).and_then([&] {
        return values::build_from(
            [&source, minimum_edge_length](const ON_SimpleArray<std::int32_t>& edge_ids, const ON_SimpleArray<std::int32_t>& vertex_ids) {
                auto geometry = std::make_unique<const Geometry>(source);
                auto slider = std::make_unique<Slider>(*geometry, edge_ids, vertex_ids, minimum_edge_length);
                Geometry primed;
                static_cast<void>(slider->Slide(primed, true, true, 0.0, 0.0));
                return std::make_unique<rhino_edge_slider>(Edge_slider<Geometry, Slider>{.geometry = std::move(geometry), .slider = std::move(slider)});
            },
            values::simple_array_of(edges),
            values::simple_array_of(vertices));
    });
}

auto create_slider(const ON_Geometry& geometry, std::span<const std::int32_t> edges, std::span<const std::int32_t> vertices, double minimum_edge_length)
    -> std::expected<std::unique_ptr<rhino_edge_slider>, values::Rhino_error> {
    return values::require(
        minimum_edge_length >= 0.0 && (!edges.empty() || !vertices.empty()) && std::in_range<int>(edges.size()) && std::in_range<int>(vertices.size()), values::Rhino_error::out_of_range)
        .and_then([&] {
            const ON_Mesh* const mesh = ON_Mesh::Cast(&geometry);
            const ON_SubD* const subd = ON_SubD::Cast(&geometry);
            return mesh != nullptr   ? create<RhinoMeshEdgeSlider>(*mesh, edges, vertices, minimum_edge_length)
                   : subd != nullptr ? create<RhinoSubDEdgeSlider>(*subd, edges, vertices, minimum_edge_length)
                                     : std::unexpected{values::Rhino_error::mismatched};
        });
}

// --- [SLIDING]

auto slide_edges(rhino_edge_slider& slider, rhino_edge_slide slide) -> std::expected<std::unique_ptr<ON_Geometry>, values::Rhino_error> {
    return values::require(ON_IsValid(slide.amount) && slide.smoothness >= 0.0 && slide.smoothness <= 1.0, values::Rhino_error::out_of_range).and_then([&] {
        return slider.held.visit([slide]<typename Geometry, typename Slider>(const Edge_slider<Geometry, Slider>& edge_slider) {
            return values::modify(std::make_unique<Geometry>(), [&](Geometry& slid) { return edge_slider.slider->Slide(slid, slide.across, slide.absolute, slide.amount, slide.smoothness); });
        });
    });
}

auto track_edges(rhino_edge_slider& slider, const ON_3dPoint& point, rhino_edge_slide slide) -> std::expected<rhino_edge_slide_track, values::Rhino_error> {
    bool positive_direction{};
    double edge_length{};
    double offset{};
    const ON_3dPoint closest = slider.held.visit([&](const auto& held) { return held.slider->ClosestPickPoint(point, slide.across, positive_direction, edge_length, offset); });
    return values::require(closest.IsValid() && ON_IsValid(offset) && (slide.absolute || (edge_length > 0.0 && ON_IsValid(edge_length))), values::Rhino_error::declined)
        .and_then([&] { return values::valid(std::copysign(slide.absolute ? offset : offset / edge_length, positive_direction ? 1.0 : -1.0)); })
        .and_then([&](double amount) {
            const rhino_edge_slide tracked{.amount = amount, .smoothness = slide.smoothness, .across = slide.across, .absolute = slide.absolute, .reserved = {}};
            return slide_edges(slider, tracked).transform([&](std::unique_ptr<ON_Geometry> geometry) {
                return rhino_edge_slide_track{.point = std::bit_cast<rhino_point>(closest), .slide = tracked, .geometry = geometry.release()};
            });
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rhino_status rhino_getter_guide_set(void* getter, const rhino_getter_guide* guide) noexcept {
    return values::boundary(
        [getter](const rhino_getter_guide& stated) {
            const auto guided = [&]<typename Getter>(auto (*set)(Getter&, const rhino_getter_guide&)->std::expected<void, values::Rhino_error>) {
                return values::present(static_cast<Getter*>(getter), values::Rhino_error::invalid).and_then([&](Getter& held) {
                    return fits<Getter>(stated).and_then([&] { return set(held, stated); });
                });
            };
            return values::require_main_thread().and_then([&] { return values::flag_set_of(stated.flags); }).and_then([&](rhino_guide_flags) {
                return values::visit_enumerator(stated.kind,
                    values::Overloaded{
                        [&](magic_enum::enum_constant<rhino_getter_kind_point>) { return guided(guide_point); },
                        [&](magic_enum::enum_constant<rhino_getter_kind_object>) { return guided(guide_object); }
                    });
            });
        },
        values::borrowed(guide));
}

extern "C" rhino_status rhino_number_option_add(void* getter, const rhino_number_option* option, int32_t* index) noexcept {
    return values::boundary(
        values::borrowed(index),
        [](CRhinoGet& held, const rhino_number_option& stated) {
            return values::require_main_thread().and_then([&] {
                return values::build_from(
                    [&](const ON_wString& english, const ON_wString& localized, double& value, rhino_number_format format) {
                        const int added = held.AddCommandOptionNumber(
                            CRhinoCommandOptionName{english.Array(), localized.Array()}, &value, nullptr, false, stated.range.t0, stated.range.t1, static_cast<int>(format));
                        return values::require(added > 0, values::Rhino_error::declined).transform([added] { return added; });
                    },
                    values::terminated_text(stated.english),
                    values::terminated_text(stated.localized),
                    values::present(stated.value, values::Rhino_error::invalid),
                    values::enumerator_of(stated.format));
            });
        },
        values::borrowed(static_cast<CRhinoGet*>(getter)),
        values::borrowed(option));
}

extern "C" rhino_status rhino_snap_read(void* getter, rhino_point resolved, rhino_snap* snap) noexcept {
    return values::boundary(
        values::borrowed(snap),
        [resolved](CRhinoGetPoint& held) { return values::require_main_thread().and_then([&] { return snap_of(held, std::bit_cast<ON_3dPoint>(resolved)); }); },
        values::borrowed(static_cast<CRhinoGetPoint*>(getter)));
}

extern "C" rhino_status rhino_snap_find(uint32_t view, rhino_point near, rhino_snap* snap) noexcept {
    return values::boundary(values::borrowed(snap), [view, near] {
        return values::require_main_thread().and_then([&] {
            return values::build_from(
                [](CRhinoView& held, const ON_3dPoint& point) static {
                    CRhinoSnapEvent event;
                    ON_3dPoint resolved;
                    return values::require(RhinoGetSnapPoint(held, point, resolved, &event), values::Rhino_error::declined).and_then([&] { return snap_of(event, resolved); });
                },
                values::view_of(view),
                values::point_of(near));
        });
    });
}

extern "C" rhino_status rhino_input_state_read(uint32_t document, rhino_input_state_flags* state) noexcept {
    return values::boundary(values::borrowed(state), [document] { return values::require_main_thread().and_then([document] { return values::document_of(document); }).transform(input_state); });
}

extern "C" rhino_status rhino_held_keys_read(rhino_key_flags* keys) noexcept {
    return values::boundary(values::borrowed(keys), [] {
        constexpr auto down = [](int key) static { return RhinoGetAsyncKeyState(key) < 0; };
        return std::expected<rhino_key_flags, values::Rhino_error>{values::held_flags(std::array{
            values::Row{.encoded = rhino_key_flags_shift, .decoded = down(VK_SHIFT)},
            values::Row{.encoded = rhino_key_flags_command, .decoded = down(VK_CONTROL)},
            values::Row{.encoded = rhino_key_flags_option, .decoded = down(VK_MENU)},
            values::Row{.encoded = rhino_key_flags_control, .decoded = (NSEvent.modifierFlags & NSEventModifierFlagControl) != 0U},
            values::Row{.encoded = rhino_key_flags_escape, .decoded = down(VK_ESCAPE)},
            values::Row{.encoded = rhino_key_flags_left_button, .decoded = down(VK_LBUTTON)},
            values::Row{.encoded = rhino_key_flags_right_button, .decoded = down(VK_RBUTTON)},
            values::Row{.encoded = rhino_key_flags_middle_button, .decoded = down(VK_MBUTTON)}
        })};
    });
}

extern "C" rhino_status rhino_edge_slider_create(const void* geometry,
    const int32_t* _Nullable edges,
    size_t edge_count,
    const int32_t* _Nullable vertices,
    size_t vertex_count,
    double minimum_edge_length,
    rhino_edge_slider* _Nullable* _Nonnull slider) noexcept {
    return values::boundary(values::borrowed(slider), [geometry, edges, edge_count, vertices, vertex_count, minimum_edge_length] {
        return values::require_main_thread().and_then([&] {
            return values::build_from(
                create_slider, values::as<ON_Geometry>(geometry), values::elements_of(edges, edge_count), values::elements_of(vertices, vertex_count), values::valid(minimum_edge_length));
        });
    });
}

extern "C" void rhino_edge_slider_destroy(rhino_edge_slider* _Nullable slider) noexcept { values::Release_on_main_thread<rhino_edge_slider>{}(slider); }

extern "C" rhino_status rhino_edge_slider_track(rhino_edge_slider* slider, rhino_point point, rhino_edge_slide slide, rhino_edge_slide_track* track) noexcept {
    return values::boundary(values::borrowed(track), [&] {
        return values::require_main_thread().and_then([&] {
            return values::build_from(
                [slide](rhino_edge_slider& held, const ON_3dPoint& at) { return track_edges(held, at, slide); }, values::present(slider, values::Rhino_error::invalid), values::point_of(point));
        });
    });
}

extern "C" rhino_status rhino_edge_slider_apply(rhino_edge_slider* slider, rhino_edge_slide slide, void* _Nullable* _Nonnull slid) noexcept {
    return values::boundary(values::borrowed(slid), [&] {
        return values::require_main_thread().and_then(
            [&] { return values::present(slider, values::Rhino_error::invalid).and_then([slide](rhino_edge_slider& held) { return slide_edges(held, slide); }); });
    });
}

}
