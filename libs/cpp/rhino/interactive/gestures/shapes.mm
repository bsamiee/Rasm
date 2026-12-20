#include "rhino/interactive/gestures/shapes.h"

#include <magic_enum/magic_enum.hpp>
#include <rhinoSdkGetCircle.h>

#include <algorithm>
#include <array>
#include <bit>
#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <optional>
#include <utility>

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

auto arc_mode(rhino_arc_mode requested) -> std::expected<std::optional<CArgsRhinoGetArc::eArcMode>, values::Rhino_error> {
    return values::enumerator_of(requested).transform([](rhino_arc_mode mode) -> std::optional<CArgsRhinoGetArc::eArcMode> {
        const auto offset = static_cast<int>(mode) - static_cast<int>(rhino_arc_mode_center_start_end);
        return mode == rhino_arc_mode_default ? std::nullopt : magic_enum::enum_cast<CArgsRhinoGetArc::eArcMode>(CArgsRhinoGetArc::center_start_end + offset);
    });
}

auto reported_mode(auto mode, auto first, auto start) {
    return magic_enum::enum_cast<decltype(first)>(std::to_underlying(mode) - std::to_underlying(start) + std::to_underlying(first)).value_or(decltype(first){});
}

template <typename Target, typename Wire, typename Decode, typename Set, typename... Enable>
auto configure(Target& target, std::optional<const Wire&> requested, Decode decode, Set set, Enable... enable) -> std::expected<void, values::Rhino_error> {
    return values::decode_optional(requested, decode).transform([&](auto&& decoded) {
        std::ranges::for_each(decoded, [&](auto& value) {
            std::invoke(set, target, value);
            (std::invoke(enable, target, TRUE), ...);
        });
    });
}

auto non_empty(const ON_wString& wide [[clang::lifetimebound]]) -> std::optional<const ON_wString&> { return wide.IsEmpty() ? std::nullopt : std::optional<const ON_wString&>{wide}; }

auto prompt(const rhino_text& text, auto set) -> std::expected<void, values::Rhino_error> {
    return values::terminated_text(text).transform([&](const ON_wString& wide) { std::ranges::for_each(non_empty(wide), [&](const ON_wString& value) { std::invoke(set, value.Array()); }); });
}

template <typename Args, typename... Rows>
auto prompts(Args& args, const Rows&... rows) -> std::expected<void, values::Rhino_error> {
    return values::each(std::array{rows...}, [&](const auto& row) {
        const auto& [text, set] = row;
        return prompt(text, std::bind_front(set, &args));
    });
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
    return {.data = data, .result = static_cast<std::int32_t>(result), .degree = 0, .point_count = 0, .deformable = false, .reserved = {}, .mode = {}};
}

auto answered(const auto& args, decltype(rhino_shape_answer::data) data, decltype(rhino_shape_answer::mode) mode) -> rhino_shape_answer {
    return {
        .data = data,
        .result = static_cast<std::int32_t>(CRhinoCommand::success),
        .degree = args.Degree(),
        .point_count = args.PointCount(),
        .deformable = args.Deformable() != 0,
        .reserved = {},
        .mode = mode
    };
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

auto radial_document(const CRhinoDoc& document) -> std::expected<void, values::Rhino_error> {
    const auto* const view = RhinoApp().ActiveView();
    return values::require(!document.IsHeadless(), values::Rhino_error::unsupported).and_then([&] {
        return values::require(view != nullptr && view->DocumentRuntimeSerialNumber() == document.RuntimeSerialNumber(), values::Rhino_error::mismatched);
    });
}

auto arc(const rhino_shape_request& request, const CRhinoDoc& document) -> std::expected<rhino_shape_answer, values::Rhino_error> {
    const auto& stated = request.data.arc;
    CArgsRhinoGetArc args;
    return arc_mode(stated.mode)
        .and_then([&](std::optional<CArgsRhinoGetArc::eArcMode> mode) {
            std::ranges::for_each(mode, std::bind_front(&CArgsRhinoGetArc::SetArcMode, &args));
            return prompt(request.prompt, [&](const wchar_t* text) {
                switch (args.ArcMode()) {
                case CArgsRhinoGetArc::center_start_end:
                case CArgsRhinoGetArc::center_start_angle:
                case CArgsRhinoGetArc::center_mid_end:
                case CArgsRhinoGetArc::center_mid_angle:
                    args.SetCenterPrompt(text);
                    break;
                case CArgsRhinoGetArc::start_mid_end:
                case CArgsRhinoGetArc::start_end_mid:
                case CArgsRhinoGetArc::start_end_dir:
                case CArgsRhinoGetArc::start_dir_end:
                case CArgsRhinoGetArc::start_end_radius:
                case CArgsRhinoGetArc::tan_tan_tan:
                case CArgsRhinoGetArc::curve_end:
                case CArgsRhinoGetArc::start_end_height:
                    args.SetStartPrompt(text);
                    break;
                }
            });
        })
        .and_then([&] {
            return values::all(radial(args, stated.radial, &CArgsRhinoGetArc::SetDefaultRadius),
                prompts(args,
                    std::pair{stated.center_prompt, &CArgsRhinoGetArc::SetCenterPrompt},
                    std::pair{stated.end_prompt, &CArgsRhinoGetArc::SetEndPrompt},
                    std::pair{stated.end_angle_prompt, &CArgsRhinoGetArc::SetEndAnglePrompt},
                    std::pair{stated.point_on_arc_prompt, &CArgsRhinoGetArc::SetPointOnArcPrompt},
                    std::pair{stated.direction_prompt, &CArgsRhinoGetArc::SetDirectionPrompt}),
                configure(args, values::borrowed(stated.radial.first), values::point_of, &CArgsRhinoGetArc::SetPoint1),
                configure(args, values::borrowed(stated.radial.second), values::point_of, &CArgsRhinoGetArc::SetPoint2),
                configure(args, values::borrowed(stated.radial.third), values::point_of, &CArgsRhinoGetArc::SetPoint3, &CArgsRhinoGetArc::SetUsePoint3),
                configure(args, values::borrowed(stated.normal), vector, &CArgsRhinoGetArc::SetNormal),
                configure(args, values::borrowed(stated.angle), values::valid, &CArgsRhinoGetArc::SetAngle));
        })
        .and_then([&] {
            std::ranges::for_each(values::borrowed(stated.accept_number), [&](bool value) { args.SetAcceptNumber(value); });
            ON_Arc made;
            const auto encode = [&](CRhinoCommand::result result) {
                const auto mode = reported_mode(args.ArcMode(), rhino_arc_mode_center_start_end, CArgsRhinoGetArc::center_start_end);
                return answer(result, made, [&](const ON_Arc& geometry) {
                    return answered(args, {.arc = {.plane = values::plane_record(geometry.plane), .radius = geometry.radius, .angle = std::bit_cast<rhino_interval>(geometry.Domain())}}, {.arc = mode});
                });
            };
            const auto construct = [&] {
                const bool interior_second = stated.mode == rhino_arc_mode_start_mid_end;
                const auto& interior = interior_second ? args.Point2() : args.Point3();
                const auto& end = interior_second ? args.Point3() : args.Point2();
                return encode(made.Create(args.Point1(), interior, end) ? CRhinoCommand::success : CRhinoCommand::failure);
            };
            const bool supplied = (stated.mode == rhino_arc_mode_start_mid_end || stated.mode == rhino_arc_mode_start_end_mid)
                                  && args.UsePoint1() && args.UsePoint2() && args.UsePoint3() && stated.normal == nullptr && stated.angle == nullptr;
            return supplied ? construct() : radial_document(document).and_then([&] { return encode(RhinoGetArc(args, made)); });
        });
}

auto circle_of(const ON_Circle& circle) -> rhino_circle { return {.plane = values::plane_record(circle.plane), .radius = circle.radius}; }

auto circle_getter(rhino_circle_mode mode) -> CRhinoCommand::result (&)(CArgsRhinoGetCircle&, ON_Circle&) {
    switch (mode) {
    case rhino_circle_mode_center:
        return RhinoGetCircleCenterRadius;
    case rhino_circle_mode_two_point:
        return RhinoGetCircle2Point;
    case rhino_circle_mode_three_point:
        return RhinoGetCircle3Point;
    case rhino_circle_mode_tan_tan_tan:
        return RhinoGetCircleTTT;
    case rhino_circle_mode_fit_points:
        return RhinoGetCircleFitPoints;
    case rhino_circle_mode_default:
    case rhino_circle_mode_tan_tan_radius:
    case rhino_circle_mode_around_curve:
        return RhinoGetCircle;
    }
    __builtin_verbose_trap("gestures", "circle mode outside rhino_circle_mode");
}

auto circle(const rhino_shape_request& request, const CRhinoDoc& document) -> std::expected<rhino_shape_answer, values::Rhino_error> {
    const auto& stated = request.data.circle;
    std::expected<void, values::Rhino_error> feedback;
    CArgsRhinoGetCircle args;
    return values::all(radial(args, stated.radial, &CArgsRhinoGetCircle::SetDefaultSize),
        values::enumerator_of(stated.mode).transform([](rhino_circle_mode) {}),
        prompts(args,
            std::pair{request.prompt, &CArgsRhinoGetCircle::SetPrompt0},
            std::pair{stated.second_prompt, &CArgsRhinoGetCircle::SetPrompt1},
            std::pair{stated.third_prompt, &CArgsRhinoGetCircle::SetPrompt2},
            std::pair{stated.diameter_prompt, &CArgsRhinoGetCircle::SetDiameterPrompt}),
        configure(args, values::borrowed(stated.radial.first), values::point_of, &CArgsRhinoGetCircle::SetPoint0, &CArgsRhinoGetCircle::SetUsePoint0),
        configure(args, values::borrowed(stated.radial.second), values::point_of, &CArgsRhinoGetCircle::SetPoint1, &CArgsRhinoGetCircle::SetUsePoint1),
        configure(args, values::borrowed(stated.radial.third), values::point_of, &CArgsRhinoGetCircle::SetPoint2),
        configure(args, values::borrowed(stated.plane), values::plane_of, &CArgsRhinoGetCircle::SetPlane, &CArgsRhinoGetCircle::SetUsePlane))
        .and_then([&] -> std::expected<rhino_shape_answer, values::Rhino_error> {
            std::ranges::for_each(values::borrowed(stated.vertical_circle), [&](bool value) { args.SetVerticalCircle(value); });
            const bool supplied = stated.mode == rhino_circle_mode_three_point && args.UsePoint0() && args.UsePoint1() && stated.radial.third != nullptr
                                  && !args.UsePlane() && !args.VerticalCircle();
            const auto encoded = [&](CRhinoCommand::result result, const ON_Circle& made, rhino_circle_mode mode) {
                return answer(result, made, [&](const ON_Circle& geometry) { return answered(args, {.circle = circle_of(geometry)}, {.circle = mode}); });
            };
            const auto given = [&] {
                ON_Circle made;
                const bool defined = made.Create(args.Point0(), args.Point1(), args.Point2());
                return encoded(defined ? CRhinoCommand::success : CRhinoCommand::failure, made, stated.mode);
            };
            const auto ask = [&] {
                return radial_document(document).and_then([&] {
                    std::ranges::for_each(values::borrowed(stated.use_diameter), [&](bool value) { args.SetUseDiameterMode(value); });
                    const auto use_size = values::borrowed(stated.use_default_size).transform([](bool use) { return use; }).or_else([&] {
                        return stated.radial.default_size != nullptr ? std::optional{true} : std::nullopt;
                    });
                    std::ranges::for_each(use_size, [&](bool use) { args.SetUseDefaultSize(use); });
                    std::ranges::for_each(values::borrowed(stated.enable_vertical_circle), [&](bool value) { args.EnableVerticalCircleOption(value); });
                    const auto draw = [&](const ON_Circle& shown) {
                        feedback = feedback.and_then([&] {
                            return values::contain(std::expected<void, values::Rhino_error>{std::unexpect, values::Rhino_error::failed}, [&] {
                                const auto wire = circle_of(shown);
                                const auto outcome = values::outcome_of(stated.preview.update(stated.preview.context, &wire));
                                return !outcome && outcome.error() != values::Rhino_error::declined ? outcome : std::expected<void, values::Rhino_error>{};
                            });
                        });
                    };
                    args.SetDynamicCircleCallback(stated.preview.update != nullptr ? std::function<void(const ON_Circle&)>{draw} : nullptr);
                    ON_Circle made;
                    auto& acquire = circle_getter(stated.mode);
                    const auto result = acquire(args, made);
                    args.SetDynamicCircleCallback({});
                    const bool interactive_mode = stated.mode == rhino_circle_mode_default || stated.mode == rhino_circle_mode_tan_tan_radius || stated.mode == rhino_circle_mode_around_curve;
                    const auto mode = interactive_mode ? reported_mode(args.GetCircleType(), rhino_circle_mode_center, CArgsRhinoGetCircle::center) : stated.mode;
                    return feedback.and_then([&] { return encoded(result, made, mode); });
                });
            };
            return supplied ? given() : ask();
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
            return values::require_main_thread().and_then([&] { return values::document_of(stated.document); }).and_then([&](CRhinoDoc& document) {
                return values::visit_enumerator(stated.kind,
                    values::Overloaded{
                        [&](magic_enum::enum_constant<rhino_shape_getter_kind_arc>) { return arc(stated, document); },
                        [&](magic_enum::enum_constant<rhino_shape_getter_kind_circle>) { return circle(stated, document); },
                        [&](magic_enum::enum_constant<rhino_shape_getter_kind_frame>) { return frame(stated); },
                        [&](magic_enum::enum_constant<rhino_shape_getter_kind_direction>) { return direction(stated); }
                    });
            });
        },
        values::borrowed(request));
}

}
