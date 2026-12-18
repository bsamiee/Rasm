#include "rhino/interactive/gestures/shapes.h"

#include <magic_enum/magic_enum.hpp>
#include <rhinoSdkGetCircle.h>

#include <algorithm>
#include <bit>
#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <optional>

#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/buffers.h"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/geometry.hpp"
#include "rhino/values/host.hpp"

namespace rhino::interactive::gestures {

namespace {

// --- [SETTINGS] ------------------------------------------------------------------------

auto arc_mode_of(rhino_arc_mode mode) noexcept -> std::optional<CArgsRhinoGetArc::eArcMode> {
    switch (mode) {
    case rhino_arc_mode_default:
        return std::nullopt;
    case rhino_arc_mode_center_start_end:
        return CArgsRhinoGetArc::center_start_end;
    case rhino_arc_mode_center_start_angle:
        return CArgsRhinoGetArc::center_start_angle;
    case rhino_arc_mode_start_mid_end:
        return CArgsRhinoGetArc::start_mid_end;
    case rhino_arc_mode_start_end_mid:
        return CArgsRhinoGetArc::start_end_mid;
    case rhino_arc_mode_start_end_dir:
        return CArgsRhinoGetArc::start_end_dir;
    case rhino_arc_mode_start_dir_end:
        return CArgsRhinoGetArc::start_dir_end;
    case rhino_arc_mode_start_end_radius:
        return CArgsRhinoGetArc::start_end_radius;
    case rhino_arc_mode_tan_tan_tan:
        return CArgsRhinoGetArc::tan_tan_tan;
    case rhino_arc_mode_curve_end:
        return CArgsRhinoGetArc::curve_end;
    case rhino_arc_mode_center_mid_end:
        return CArgsRhinoGetArc::center_mid_end;
    case rhino_arc_mode_center_mid_angle:
        return CArgsRhinoGetArc::center_mid_angle;
    case rhino_arc_mode_start_end_height:
        return CArgsRhinoGetArc::start_end_height;
    }
    __builtin_verbose_trap("gestures", "arc mode outside rhino_arc_mode");
}

auto circle_mode_of(rhino_circle_mode mode) noexcept -> std::optional<CArgsRhinoGetCircle::eCircleResult> {
    switch (mode) {
    case rhino_circle_mode_default:
        return std::nullopt;
    case rhino_circle_mode_center:
        return CArgsRhinoGetCircle::center;
    case rhino_circle_mode_two_point:
        return CArgsRhinoGetCircle::twopt;
    case rhino_circle_mode_three_point:
        return CArgsRhinoGetCircle::threept;
    case rhino_circle_mode_tan_tan_radius:
        return CArgsRhinoGetCircle::ttr;
    case rhino_circle_mode_tan_tan_tan:
        return CArgsRhinoGetCircle::ttt;
    case rhino_circle_mode_fit_points:
        return CArgsRhinoGetCircle::fitpoints;
    case rhino_circle_mode_around_curve:
        return CArgsRhinoGetCircle::around;
    }
    __builtin_verbose_trap("gestures", "circle mode outside rhino_circle_mode");
}

template <typename Target, typename Wire, typename Decode, typename Set>
auto configure(Target& target, std::optional<Wire&> requested, Decode decode, Set set) -> std::expected<void, values::Rhino_error> {
    return requested.transform([&](const Wire& value) { return std::invoke(decode, value).transform([&](auto decoded) { std::invoke(set, target, decoded); }); })
        .value_or(std::expected<void, values::Rhino_error>{});
}

auto non_empty(const ON_wString& wide [[clang::lifetimebound]]) -> std::optional<const ON_wString&> { return wide.IsEmpty() ? std::nullopt : std::optional<const ON_wString&>{wide}; }

auto prompt(const rhino_text& text, auto set) -> std::expected<void, values::Rhino_error> {
    return values::terminated_text(text).transform([&](const ON_wString& wide) { std::ranges::for_each(non_empty(wide), [&](const ON_wString& value) { std::invoke(set, value.Array()); }); });
}

auto vector(const rhino_vector& value) -> std::expected<ON_3dVector, values::Rhino_error> {
    const auto direction = std::bit_cast<ON_3dVector>(value);
    return values::require(direction.IsValid() && !direction.IsZero(), values::Rhino_error::invalid).transform([&] { return direction; });
}

template <typename Args>
auto radial(Args& args, const rhino_radial_request& request, void (Args::*size)(double)) -> std::expected<void, values::Rhino_error> {
    const auto positive_count = [](std::int32_t value) { return values::require(value > 0, values::Rhino_error::out_of_range).transform([=] { return value; }); };
    return values::all(configure(args, values::borrowed(request.default_size), values::positive, size),
        configure(args, values::borrowed(request.degree), positive_count, &Args::SetDegree),
        configure(args, values::borrowed(request.point_count), positive_count, &Args::SetPointCount),
        prompt(request.radius_prompt, [&](const wchar_t* text) { args.SetRadiusPrompt(text); }))
        .transform([&] {
            std::ranges::for_each(values::borrowed(request.allow_deformable), [&](bool value) { args.SetAllowDeformable(value); });
            std::ranges::for_each(values::borrowed(request.deformable), [&](bool value) { args.SetDeformable(value); });
            std::ranges::for_each(values::borrowed(request.use_active_layer_linetype), [&](bool value) { args.SetUseActiveLayerLinetype(value); });
        });
}

auto answered(CRhinoCommand::result result, decltype(rhino_shape_answer::data) data = {}) -> rhino_shape_answer {
    return {.data = data, .result = static_cast<std::int32_t>(result), .degree = 0, .point_count = 0, .deformable = false, .reserved = {}};
}

auto answered(const auto& args, decltype(rhino_shape_answer::data) data) -> rhino_shape_answer {
    return {.data = data, .result = static_cast<std::int32_t>(CRhinoCommand::success), .degree = args.Degree(), .point_count = args.PointCount(), .deformable = args.Deformable() != 0, .reserved = {}};
}

template <typename Geometry, std::invocable<const Geometry&> Encode>
auto answer(CRhinoCommand::result result, const Geometry& geometry, Encode encode) -> std::expected<rhino_shape_answer, values::Rhino_error> {
    return result == CRhinoCommand::success ? values::check(geometry).transform(encode) : std::expected<rhino_shape_answer, values::Rhino_error>{answered(result)};
}

template <CRhinoGet::result Accepted, typename Read, typename Encode>
auto answer(const CRhinoGet& getter, CRhinoGet::result result, Read read, Encode encode) -> std::expected<rhino_shape_answer, values::Rhino_error> {
    const auto ended = [&] {
        const auto command = getter.CommandResult();
        return result == CRhinoGet::nothing ? CRhinoCommand::nothing : command == CRhinoCommand::success ? CRhinoCommand::failure : command;
    };
    return result == Accepted ? answer(CRhinoCommand::success, std::invoke(read), encode) : std::expected<rhino_shape_answer, values::Rhino_error>{answered(ended())};
}

// --- [ACQUISITION] ---------------------------------------------------------------------

auto arc(const rhino_shape_request& request) -> std::expected<rhino_shape_answer, values::Rhino_error> {
    const auto& stated = request.data.arc;
    CArgsRhinoGetArc args;
    return values::enumerator_of(stated.mode)
        .and_then([&](rhino_arc_mode mode) {
            std::ranges::for_each(arc_mode_of(mode), [&](CArgsRhinoGetArc::eArcMode held) { args.SetArcMode(held); });
            return prompt(request.prompt, [&](const wchar_t* text) {
                const auto chosen = args.ArcMode();
                const bool centered = chosen == CArgsRhinoGetArc::center_start_end || chosen == CArgsRhinoGetArc::center_start_angle || chosen == CArgsRhinoGetArc::center_mid_end
                                      || chosen == CArgsRhinoGetArc::center_mid_angle;
                std::invoke(centered ? &CArgsRhinoGetArc::SetCenterPrompt : &CArgsRhinoGetArc::SetStartPrompt, args, text);
            });
        })
        .and_then([&] {
            return values::all(radial(args, stated.radial, &CArgsRhinoGetArc::SetDefaultRadius),
                prompt(stated.center_prompt, [&](const wchar_t* text) { args.SetCenterPrompt(text); }),
                prompt(stated.end_prompt, [&](const wchar_t* text) { args.SetEndPrompt(text); }),
                prompt(stated.end_angle_prompt, [&](const wchar_t* text) { args.SetEndAnglePrompt(text); }),
                prompt(stated.point_on_arc_prompt, [&](const wchar_t* text) { args.SetPointOnArcPrompt(text); }),
                prompt(stated.direction_prompt, [&](const wchar_t* text) { args.SetDirectionPrompt(text); }),
                configure(args, values::borrowed(stated.radial.first), values::point_of, &CArgsRhinoGetArc::SetPoint1),
                configure(args, values::borrowed(stated.radial.second), values::point_of, &CArgsRhinoGetArc::SetPoint2),
                configure(args,
                    values::borrowed(stated.radial.third),
                    values::point_of,
                    [](CArgsRhinoGetArc& getter, const ON_3dPoint& at) {
                        getter.SetPoint3(at);
                        getter.SetUsePoint3();
                    }),
                configure(args, values::borrowed(stated.normal), vector, &CArgsRhinoGetArc::SetNormal),
                configure(args, values::borrowed(stated.angle), values::valid, &CArgsRhinoGetArc::SetAngle));
        })
        .and_then([&] {
            std::ranges::for_each(values::borrowed(stated.accept_number), [&](bool value) { args.SetAcceptNumber(value); });
            ON_Arc made;
            const auto result = RhinoGetArc(args, made);
            return answer(result, made, [&](const ON_Arc& geometry) {
                return answered(args, {.arc = {.plane = values::plane_record(geometry.plane), .radius = geometry.radius, .angle = std::bit_cast<rhino_interval>(geometry.Domain())}});
            });
        });
}

auto circle(const rhino_shape_request& request) -> std::expected<rhino_shape_answer, values::Rhino_error> {
    const auto& stated = request.data.circle;
    CArgsRhinoGetCircle args;
    return values::all(radial(args, stated.radial, &CArgsRhinoGetCircle::SetDefaultSize),
        values::enumerator_of(stated.mode).transform([&](rhino_circle_mode mode) {
            std::ranges::for_each(circle_mode_of(mode), [&](CArgsRhinoGetCircle::eCircleResult held) { args.SetCircleType(held); });
        }),
        prompt(request.prompt, [&](const wchar_t* text) { args.SetPrompt0(text); }),
        prompt(stated.second_prompt, [&](const wchar_t* text) { args.SetPrompt1(text); }),
        prompt(stated.third_prompt, [&](const wchar_t* text) { args.SetPrompt2(text); }),
        prompt(stated.diameter_prompt, [&](const wchar_t* text) { args.SetDiameterPrompt(text); }),
        configure(args,
            values::borrowed(stated.radial.first),
            values::point_of,
            [](CArgsRhinoGetCircle& getter, const ON_3dPoint& at) {
                getter.SetPoint0(at);
                getter.SetUsePoint0();
            }),
        configure(args,
            values::borrowed(stated.radial.second),
            values::point_of,
            [](CArgsRhinoGetCircle& getter, const ON_3dPoint& at) {
                getter.SetPoint1(at);
                getter.SetUsePoint1();
            }),
        configure(args, values::borrowed(stated.radial.third), values::point_of, &CArgsRhinoGetCircle::SetPoint2),
        configure(args,
            values::borrowed(stated.plane),
            values::plane_of,
            [](CArgsRhinoGetCircle& getter, const ON_Plane& plane) {
                getter.SetPlane(plane);
                getter.SetUsePlane();
            }))
        .and_then([&] {
            std::ranges::for_each(values::borrowed(stated.use_diameter), [&](bool value) { args.SetUseDiameterMode(value); });
            const auto apply_default = [&] { args.SetUseDefaultSize(stated.use_default_size != nullptr ? *stated.use_default_size : true); };
            constexpr auto skip = [] static noexcept {};
            stated.use_default_size != nullptr || stated.radial.default_size != nullptr ? apply_default() : skip();
            std::ranges::for_each(values::borrowed(stated.vertical_circle), [&](bool value) { args.SetVerticalCircle(value); });
            std::ranges::for_each(values::borrowed(stated.enable_vertical_circle), [&](bool value) { args.EnableVerticalCircleOption(value); });
            ON_Circle made;
            const auto result = RhinoGetCircle(args, made);
            return answer(result, made, [&](const ON_Circle& geometry) { return answered(args, {.circle = {.plane = values::plane_record(geometry.plane), .radius = geometry.radius}}); });
        });
}

auto frame(const rhino_shape_request& request) -> std::expected<rhino_shape_answer, values::Rhino_error> {
    const auto& stated = request.data.frame;
    CRhinoGetFrameOnObject getter;
    getter.SetDocument(request.document);
    getter.AcceptNothing(stated.accept_nothing ? TRUE : FALSE);
    getter.EnableTransparentCommands(stated.transparent_commands ? TRUE : FALSE);
    return values::all(prompt(request.prompt, [&](const wchar_t* text) { getter.SetFramePrompt(text); }),
        values::require(stated.geometry != nullptr && getter.SetObjectOn(static_cast<const ON_Object*>(stated.geometry)) != FALSE, values::Rhino_error::mismatched))
        .and_then([&] {
            const auto got = getter.GetFrame();
            return answer<CRhinoGet::frame>(
                getter, got, [&] -> const ON_Plane& { return getter.Frame(); }, [](const ON_Plane& plane) static { return answered(CRhinoCommand::success, {.frame = values::plane_record(plane)}); });
        });
}

auto direction(const rhino_shape_request& request) -> std::expected<rhino_shape_answer, values::Rhino_error> {
    const auto& stated = request.data.direction;
    CRhinoGetDirection getter;
    getter.SetDocument(request.document);
    getter.AcceptNothing(stated.accept_nothing ? TRUE : FALSE);
    getter.EnableTransparentCommands(stated.transparent_commands ? TRUE : FALSE);
    return values::all(prompt(request.prompt, [&](const wchar_t* text) { getter.SetCommandPrompt(text); }),
        prompt(stated.second_prompt, [&](const wchar_t* text) { getter.SetSecondPrompt(text); }),
        configure(getter, values::borrowed(stated.base), values::point_of, &CRhinoGetDirection::SetBase),
        configure(getter, values::borrowed(stated.initial), vector, &CRhinoGetDirection::SetDefault))
        .and_then([&] {
            const auto got = getter.GetDirection();
            return answer<CRhinoGet::direction>(
                getter, got, [&] { return getter.Direction(); }, [](const ON_3dVector& value) static { return answered(CRhinoCommand::success, {.direction = std::bit_cast<rhino_vector>(value)}); });
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rhino_status rhino_shape_get(const rhino_shape_request* request, rhino_shape_answer* answer) noexcept {
    return values::boundary(
        values::borrowed(answer),
        [](const rhino_shape_request& stated) {
            return values::require_main_thread().and_then([&] { return values::document_of(stated.document); }).and_then([&](CRhinoDoc&) {
                return values::visit_enumerator(stated.kind,
                    values::Overloaded{
                        [&](magic_enum::enum_constant<rhino_shape_getter_kind_arc>) { return arc(stated); },
                        [&](magic_enum::enum_constant<rhino_shape_getter_kind_circle>) { return circle(stated); },
                        [&](magic_enum::enum_constant<rhino_shape_getter_kind_frame>) { return frame(stated); },
                        [&](magic_enum::enum_constant<rhino_shape_getter_kind_direction>) { return direction(stated); }
                    });
            });
        },
        values::borrowed(request));
}

}
