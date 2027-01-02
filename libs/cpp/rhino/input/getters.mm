#include "getters.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <ranges>

#import <AppKit/NSEvent.h>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "rhino/boundary.hxx"
#include "rhino/enumerations.hxx"
#include "rhino/errors.h"
#include "rhino/errors.hxx"
#include "rhino/geometry.h"
#include "rhino/geometry.hxx"
#include "rhino/guides.h"
#include "rhino/identities.h"
#include "rhino/identities.hxx"
#include "rhino/text.hxx"
#include "rhino/threads.hxx"
#include "rhino/widgets/hosts/overlay.hxx"
#include "rhino/widgets/interaction/guides.hxx"
#include "rhino/widgets/interaction/pointers.hxx"

using data::outcomes::borrowed;
using data::outcomes::build_from;
using data::outcomes::decode_optional;
using data::outcomes::present;
using data::outcomes::require;

namespace rhino::input {

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Snap_edge {
    double parameter{ON_UNSET_VALUE};
    int trim{-1};
    rhino_object_component reference{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GETTERS]

auto configure(CRhinoGet& getter, const rhino_getter_settings& settings) -> std::expected<void, values::Rhino_error> {
    return values::flag_set_of(settings.flags).and_then([&](rhino_getter_flags flags) {
        const auto point = getter.IsGetPoint() ? std::optional<CRhinoGetPoint&>{static_cast<CRhinoGetPoint&>(getter)} : std::nullopt;
        const auto object = getter.IsGetObject() ? std::optional<CRhinoGetObject&>{static_cast<CRhinoGetObject&>(getter)} : std::nullopt;
        const auto expiring = borrowed(magic_enum::enum_flags_test(flags, rhino_getter_flags_immediate_timeout) ? &getter : nullptr);
        const bool ignores = magic_enum::enum_flags_test(flags, rhino_getter_flags_ignores_history_dependents);
        const auto lent = [&settings] {
            return present(settings.geometry, values::Rhino_error::invalid).transform([](const ON_Geometry& geometry) {
                return std::shared_ptr<const ON_Geometry>{std::shared_ptr<void>{}, &geometry};
            });
        };
        const auto guided = [&](const rhino_guide& stated) { return widgets::guide_of(stated, lent).and_then([&](const widgets::Guide& guide) { return widgets::aid(guide, *point); }); };
        return require((point || (settings.preview.units == nullptr && settings.guide == nullptr)) && (object || !ignores), values::Rhino_error::mismatched)
            .and_then([&settings] { return values::terminated_text(settings.preview); })
            .and_then([&](const ON_wString& preview) {
                return data::outcomes::each(borrowed(settings.guide), guided).transform([&] {
                    std::ranges::for_each(point, [&preview](CRhinoGetPoint& held) { held.SetStringPreview(preview); });
                    std::ranges::for_each(object, [ignores](CRhinoGetObject& held) { held.EnableIgnoreHistoryDependents(ignores); });
                    std::ranges::for_each(expiring, &CRhinoGet::SetImmediateTimeout);
                });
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
    const bool snapped = widgets::Snap_mark::observed(event);
    const auto edge = accepted.or_else([&] { return snapped ? edge_of(event.m_objref, borrowed(event.m_objref.Edge()), event.m_snap_t, borrowed(event.m_objref.Trim())) : std::nullopt; });
    return require(snapped || locked || edge || elevator, values::Rhino_error::declined).transform([&] {
        const auto captured = edge.value_or(Snap_edge{});
        const auto measure = [&](double CRhinoSnapEvent::* field) { return snapped ? event.*field : ON_UNSET_VALUE; };
        return rhino_snap{
            .point = std::bit_cast<rhino_point>(snapped ? event.m_snap___point : ON_3dPoint::UnsetPoint),
            .resolved = std::bit_cast<rhino_point>(resolved.IsValid() ? resolved : ON_3dPoint::UnsetPoint),
            .near_point = std::bit_cast<rhino_point>(snapped ? event.m_near_point : ON_3dPoint::UnsetPoint),
            .on = snapped ? values::component_of(event.m_objref) : rhino_object_component{},
            .across = snapped ? values::component_of(event.m_second_objref) : rhino_object_component{},
            .edge = captured.reference,
            .reserved0 = 0U,
            .locked = locked.transform(values::line_record).value_or(rhino_line{}),
            .elevator = elevator.transform(values::line_record).value_or(rhino_line{}),
            .parameter = measure(&CRhinoSnapEvent::m_snap_t),
            .near_parameter = measure(&CRhinoSnapEvent::m_near_t),
            .edge_parameter = captured.parameter,
            .depth = measure(&CRhinoSnapEvent::m_snap_depth),
            .distance = measure(&CRhinoSnapEvent::m_snap_distance),
            .near_depth = measure(&CRhinoSnapEvent::m_near_depth),
            .near_distance = measure(&CRhinoSnapEvent::m_near_distance),
            .mode = static_cast<std::uint32_t>(event.m_snap_mode),
            .secondary = snapped ? event.SecondarySnapModes() : 0U,
            .trim = captured.trim,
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
    return values::boundary(values::main_thread_only(configure), borrowed(getter), borrowed(settings));
}

extern "C" rhino_status rhino_number_option_add(CRhinoGet* getter, const rhino_number_option* option, int32_t* index) noexcept {
    return values::boundary(borrowed(index),
        values::main_thread_only([](CRhinoGet& held, const rhino_number_option& stated) static {
            const auto [lower, upper] = stated.range;
            const auto unset = [](double limit) static { return ON_CompareDouble(limit, ON_UNSET_VALUE) == 0; };
            const bool ordered = (unset(lower) || ON_IsValid(lower)) && (unset(upper) || (ON_IsValid(upper) && lower <= upper));
            return build_from(
                [&](const ON_wString& english, const ON_wString& localized, double& value, rhino_number_format format) {
                    const int added = held.AddCommandOptionNumber(CRhinoCommandOptionName{english.Array(), localized.Array()}, &value, nullptr, false, lower, upper, static_cast<int>(format));
                    return require(added > 0, values::Rhino_error::declined).transform([added] { return added; });
                },
                values::terminated_text(stated.english),
                values::terminated_text(stated.localized),
                require(ordered, values::Rhino_error::invalid).and_then([&] { return present(stated.value, values::Rhino_error::invalid); }),
                values::enumerator_of(stated.format));
        }),
        borrowed(getter),
        borrowed(option));
}

extern "C" rhino_status rhino_snap_read(CRhinoGetPoint* _Nullable getter, uint32_t view, rhino_point point, rhino_snap* snap) noexcept {
    return values::boundary(borrowed(snap), values::main_thread_only([=] {
        const auto held = borrowed(getter);
        return held ? snap_of(*held, std::bit_cast<ON_3dPoint>(point)) : build_from(snap_near, values::view_of(view), values::point_of(point));
    }));
}

// --- [KEYBOARD]

namespace {

auto view_focus(unsigned int document) -> widgets::Focused_input;

template <auto HasFocus, auto Composition>
struct Keyboard {
    friend auto view_focus(unsigned int document) -> widgets::Focused_input {
        ON_SimpleArray<unsigned int> views;
        CRhinoView::GetViewList(document, views);
        const auto found = data::outcomes::find(views, HasFocus);
        const auto entering = [&]<typename... Fields>(bool (*composition)(unsigned int, Fields&...)) { return [&](Fields... fields) { return composition(*found, fields...); }(Fields{}...); };
        return {.focused = found.has_value(), .entering = found && entering(Composition)};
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
    const auto observed = [&] {
        [[clang::no_destroy]] static std::optional<Prompt> current;
        auto& prompt = current && current->owner == document ? *current : current.emplace(document);
        const bool requested = busy || text.EqualOrdinal(prompt.requested, false);
        prompt.requested = requested ? text : ON_wString::EmptyString;
        const auto& idle = prompt.idle ? *prompt.idle : requested ? ON_wString::EmptyString : prompt.idle.emplace(text);
        return (busy || !requested) && !text.EqualOrdinal(idle, false);
    };
    return RhinoApp().GetCommandPrompt(text) && text.IsNotEmpty() && observed();
}

auto input_state(const CRhinoDoc& document) -> rhino_input_state_flags {
    const auto serial = document.RuntimeSerialNumber();
    const bool command = document.InCommand() > 0;
    const bool reading = document.InGet() != nullptr || document.InGetMeshes() != nullptr;
    const bool owns_prompt = command || (RhinoApp().InCommand() == 0 && serial == CRhinoDoc::TargetDocSerialNumber());
    const bool prompted = owns_prompt && has_input_prompt(serial, command || reading);
    const auto tracked = widgets::focused_input(serial);
    const widgets::Focused_input focus = tracked ? *tracked : view_focus(serial);
    return values::held_flags(std::array{
        values::Row{.encoded = rhino_input_state_flags_in_command, .decoded = command},
        values::Row{.encoded = rhino_input_state_flags_prompt_active, .decoded = reading || prompted},
        values::Row{.encoded = rhino_input_state_flags_overlay_focused, .decoded = focus.focused},
        values::Row{.encoded = rhino_input_state_flags_overlay_entering, .decoded = focus.entering}
    });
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
    return values::boundary(borrowed(state), values::main_thread_only([document] {
        const auto stated = document == CRhinoDoc::NullRuntimeSerialNumber ? std::nullopt : std::optional{document};
        return decode_optional(stated, values::document_of).transform([](const auto& held) static {
            return rhino_input_state{.flags = held.transform(input_state).value_or(rhino_input_state_flags_none), .keys = held_keys()};
        });
    }));
}

}
