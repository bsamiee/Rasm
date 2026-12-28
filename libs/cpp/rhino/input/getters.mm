#include "getters.h"

#import <AppKit/NSEvent.h>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <ranges>
#include <utility>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/requirements.hpp"
#include "rhino/boundary.hpp"
#include "rhino/enumerations.hpp"
#include "rhino/errors.h"
#include "rhino/errors.hpp"
#include "rhino/geometry.h"
#include "rhino/geometry.hpp"
#include "rhino/guides.h"
#include "rhino/identities.h"
#include "rhino/identities.hpp"
#include "rhino/text.hpp"
#include "rhino/threads.hpp"
#include "rhino/widgets/hosts/overlay.hpp"
#include "rhino/widgets/interaction/guides.hpp"
#include "rhino/widgets/interaction/pointers.hpp"

using data::outcomes::all;
using data::outcomes::borrowed;
using data::outcomes::build_from;
using data::outcomes::decode_optional;
using data::outcomes::present;
using data::outcomes::require;

namespace rhino::input {

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Snap_edge {
    double parameter;
    int trim;
    rhino_object_component reference;
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GETTERS]

namespace {

auto configure(CRhinoGet& getter, const rhino_getter_settings& settings, rhino_getter_flags flags) -> std::expected<void, values::Rhino_error> {
    const auto point = getter.IsGetPoint() ? std::optional<CRhinoGetPoint&>{static_cast<CRhinoGetPoint&>(getter)} : std::nullopt;
    const auto object = getter.IsGetObject() ? std::optional<CRhinoGetObject&>{static_cast<CRhinoGetObject&>(getter)} : std::nullopt;
    const auto expiring = magic_enum::enum_flags_test(flags, rhino_getter_flags_immediate_timeout) ? std::optional<CRhinoGet&>{getter} : std::nullopt;
    const bool ignores = magic_enum::enum_flags_test(flags, rhino_getter_flags_ignores_history_dependents);
    const auto lent = [&settings] {
        return present(settings.geometry, values::Rhino_error::invalid).transform([](const ON_Geometry& geometry) { return std::shared_ptr<const ON_Geometry>{std::shared_ptr<void>{}, &geometry}; });
    };
    const auto guided = [&](const rhino_guide& stated) {
        return build_from(
            [](CRhinoGetPoint& held, const widgets::Guide& guide) { return widgets::aid(guide, held); }, present(point, values::Rhino_error::mismatched), widgets::guide_of(stated, lent));
    };
    return require((point || settings.preview.units == nullptr) && (object || !ignores), values::Rhino_error::mismatched)
        .and_then([&settings] { return values::terminated_text(settings.preview); })
        .and_then([&](const ON_wString& preview) {
            return borrowed(settings.guide).transform(guided).value_or(all<values::Rhino_error>()).transform([&] {
                std::ranges::for_each(point, [&preview](CRhinoGetPoint& held) { held.SetStringPreview(preview); });
                std::ranges::for_each(object, [ignores](CRhinoGetObject& held) { held.EnableIgnoreHistoryDependents(ignores); });
                std::ranges::for_each(expiring, &CRhinoGet::SetImmediateTimeout);
            });
        });
}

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
    const bool snapped = widgets::Snap_mark::observed(event);
    const auto edge = accepted.or_else([&] { return snapped ? edge_of(event.m_objref, borrowed(event.m_objref.Edge()), event.m_snap_t, borrowed(event.m_objref.Trim())) : std::nullopt; });
    return require(snapped || locked || edge || elevator, values::Rhino_error::declined).transform([&] {
        return rhino_snap{
            .point = std::bit_cast<rhino_point>(snapped ? event.m_snap___point : ON_3dPoint::UnsetPoint),
            .resolved = std::bit_cast<rhino_point>(resolved.IsValid() ? resolved : ON_3dPoint::UnsetPoint),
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
        const auto edge = getter.PointOnObject(reference) != 0 ? borrowed(getter.PointOnEdge(&parameter, trim)) : std::nullopt;
        return edge_of(reference, edge, parameter, borrowed(trim));
    };
    return snap_of(getter.SnapEvent(), resolved, locked, widgets::Defined_drag::elevator_of(getter), getter.Result() == CRhinoGet::point ? accepted() : std::nullopt);
}

auto snap_near(CRhinoView& view, const ON_3dPoint& near) -> std::expected<rhino_snap, values::Rhino_error> {
    CRhinoSnapEvent event;
    ON_3dPoint resolved;
    return require(RhinoGetSnapPoint(view, near, resolved, &event), values::Rhino_error::declined).and_then([&] { return snap_of(event, resolved); });
}

}

extern "C" rhino_status rhino_getter_configure(CRhinoGet* getter, const rhino_getter_settings* settings) noexcept {
    return values::boundary(
        [](CRhinoGet& held, const rhino_getter_settings& stated) {
            return values::require_main_thread().and_then([&] { return values::flag_set_of(stated.flags); }).and_then([&](rhino_getter_flags flags) { return configure(held, stated, flags); });
        },
        borrowed(getter),
        borrowed(settings));
}

extern "C" rhino_status rhino_number_option_add(CRhinoGet* getter, const rhino_number_option* option, int32_t* index) noexcept {
    return values::boundary(
        borrowed(index),
        [](CRhinoGet& held, const rhino_number_option& stated) {
            return values::require_main_thread().and_then([&] {
                return build_from(
                    [&](const ON_wString& english, const ON_wString& localized, double& value, rhino_number_format format) {
                        const int added = held.AddCommandOptionNumber(
                            CRhinoCommandOptionName{english.Array(), localized.Array()}, &value, nullptr, false, stated.range.t0, stated.range.t1, static_cast<int>(format));
                        return require(added > 0, values::Rhino_error::declined).transform([added] { return added; });
                    },
                    values::terminated_text(stated.english),
                    values::terminated_text(stated.localized),
                    present(stated.value, values::Rhino_error::invalid),
                    values::enumerator_of(stated.format));
            });
        },
        borrowed(getter),
        borrowed(option));
}

extern "C" rhino_status rhino_snap_read(CRhinoGetPoint* _Nullable getter, uint32_t view, rhino_point point, rhino_snap* snap) noexcept {
    return values::boundary(borrowed(snap), [=] {
        return values::require_main_thread().and_then([=] {
            const auto held = borrowed(getter);
            return held ? snap_of(*held, std::bit_cast<ON_3dPoint>(point)) : build_from(snap_near, values::view_of(view), values::point_of(point));
        });
    });
}

// --- [KEYBOARD]

namespace {

auto view_focus(unsigned int document) -> widgets::Focused_input;

template <auto HasFocus, auto Composition>
struct Keyboard {
    friend auto view_focus(unsigned int document) -> widgets::Focused_input {
        ON_SimpleArray<unsigned int> views;
        CRhinoView::GetViewList(document, views);
        const auto found = std::ranges::find_if(views, HasFocus);
        const bool focused = found != std::ranges::end(views);
        std::array<int, 5> state{};
        return {.focused = focused, .entering = focused && Composition(*found, state[0], state[1], state[2], state[3], state[4])};
    }
};

template struct Keyboard<&CRhinoUserInterfaceObject::HasKeyboardFocusObject, &CRhinoUserInterfaceObject::GetCompositionStateHandler>;

auto has_input_prompt(unsigned int document, bool busy) -> bool {
    struct Prompt {
        unsigned int owner;
        std::optional<ON_wString> idle;
        ON_wString requested;
    };

    ON_wString text;
    const bool displayed = RhinoApp().GetCommandPrompt(text) && text.IsNotEmpty();
    [[clang::no_destroy]] static std::optional<Prompt> current;
    auto& prompt = current && current->owner == document ? *current : current.emplace(document);
    const bool retained = displayed && text.EqualOrdinal(prompt.requested, false);
    const auto& idle = prompt.idle ? *prompt.idle : busy || retained ? ON_wString::EmptyString : prompt.idle.emplace(text);
    prompt.requested = busy || retained ? text : ON_wString::EmptyString;
    return displayed && (busy || !retained) && !text.EqualOrdinal(idle, false);
}

auto input_state(const CRhinoDoc& document) -> rhino_input_state_flags {
    const auto serial = document.RuntimeSerialNumber();
    const bool command = document.InCommand() > 0;
    const bool reading = document.InGet() != nullptr;
    const bool prompted = serial == CRhinoDoc::TargetDocSerialNumber() && has_input_prompt(serial, command || reading);
    const auto tracked = widgets::focused_input(serial);
    const widgets::Focused_input focus = tracked ? *tracked : view_focus(serial);
    return values::held_flags(std::to_array<values::Row<rhino_input_state_flags, bool>>(
        {{.encoded = rhino_input_state_flags_in_command, .decoded = command},
            {.encoded = rhino_input_state_flags_prompt_active, .decoded = reading || prompted},
            {.encoded = rhino_input_state_flags_overlay_focused, .decoded = focus.focused},
            {.encoded = rhino_input_state_flags_overlay_entering, .decoded = focus.entering}}));
}

auto held_keys() -> rhino_key_flags {
    constexpr auto down = [](int key) static { return RhinoGetAsyncKeyState(key) < 0; };
    return values::held_flags(std::array{
        values::Row{.encoded = rhino_key_flags_shift, .decoded = down(VK_SHIFT)},
        values::Row{.encoded = rhino_key_flags_command, .decoded = down(VK_CONTROL)},
        values::Row{.encoded = rhino_key_flags_option, .decoded = down(VK_MENU)},
        values::Row{.encoded = rhino_key_flags_control, .decoded = (NSEvent.modifierFlags & NSEventModifierFlagControl) != 0U},
        values::Row{.encoded = rhino_key_flags_escape, .decoded = down(VK_ESCAPE)},
        values::Row{.encoded = rhino_key_flags_left_button, .decoded = down(VK_LBUTTON)},
        values::Row{.encoded = rhino_key_flags_right_button, .decoded = down(VK_RBUTTON)},
        values::Row{.encoded = rhino_key_flags_middle_button, .decoded = down(VK_MBUTTON)}
    });
}

}

extern "C" rhino_status rhino_input_state_read(uint32_t document, rhino_input_state* state) noexcept {
    return values::boundary(borrowed(state), [document] {
        const auto stated = document == CRhinoDoc::NullRuntimeSerialNumber ? std::nullopt : std::optional{document};
        return values::require_main_thread().and_then([&] { return decode_optional(stated, values::document_of); }).transform([](const auto& held) {
            return rhino_input_state{.flags = held.transform(input_state).value_or(rhino_input_state_flags_none), .keys = held_keys()};
        });
    });
}

}
