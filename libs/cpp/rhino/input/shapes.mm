#include "shapes.h"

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

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "data/outcomes/overloaded.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "rhino/boundary.hxx"
#include "rhino/buffers.h"
#include "rhino/enumerations.hxx"
#include "rhino/errors.h"
#include "rhino/errors.hxx"
#include "rhino/geometry.h"
#include "rhino/geometry.hxx"
#include "rhino/identities.hxx"
#include "rhino/text.hxx"

using data::outcomes::all;
using data::outcomes::borrowed;
using data::outcomes::decode_optional;
using data::outcomes::each;
using data::outcomes::Overloaded;
using data::outcomes::require;

namespace rhino::input {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Arc_mode {
    rhino_arc_mode requested;
    CArgsRhinoGetArc::eArcMode mode;
    decltype(&CArgsRhinoGetArc::SetStartPrompt) prompt{&CArgsRhinoGetArc::SetStartPrompt};
};

struct Circle_mode {
    rhino_circle_mode requested;
    CArgsRhinoGetCircle::eCircleResult mode;
    decltype(&RhinoGetCircle) acquire{RhinoGetCircle};
};

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array arcs{
    Arc_mode{.requested = rhino_arc_mode_center_start_end, .mode = CArgsRhinoGetArc::center_start_end, .prompt = &CArgsRhinoGetArc::SetCenterPrompt},
    Arc_mode{.requested = rhino_arc_mode_center_start_angle, .mode = CArgsRhinoGetArc::center_start_angle, .prompt = &CArgsRhinoGetArc::SetCenterPrompt},
    Arc_mode{.requested = rhino_arc_mode_start_mid_end, .mode = CArgsRhinoGetArc::start_mid_end},
    Arc_mode{.requested = rhino_arc_mode_start_end_mid, .mode = CArgsRhinoGetArc::start_end_mid},
    Arc_mode{.requested = rhino_arc_mode_start_end_dir, .mode = CArgsRhinoGetArc::start_end_dir},
    Arc_mode{.requested = rhino_arc_mode_start_dir_end, .mode = CArgsRhinoGetArc::start_dir_end},
    Arc_mode{.requested = rhino_arc_mode_start_end_radius, .mode = CArgsRhinoGetArc::start_end_radius},
    Arc_mode{.requested = rhino_arc_mode_tan_tan_tan, .mode = CArgsRhinoGetArc::tan_tan_tan},
    Arc_mode{.requested = rhino_arc_mode_curve_end, .mode = CArgsRhinoGetArc::curve_end},
    Arc_mode{.requested = rhino_arc_mode_center_mid_end, .mode = CArgsRhinoGetArc::center_mid_end, .prompt = &CArgsRhinoGetArc::SetCenterPrompt},
    Arc_mode{.requested = rhino_arc_mode_center_mid_angle, .mode = CArgsRhinoGetArc::center_mid_angle, .prompt = &CArgsRhinoGetArc::SetCenterPrompt},
    Arc_mode{.requested = rhino_arc_mode_start_end_height, .mode = CArgsRhinoGetArc::start_end_height}
};

constexpr std::array circles{
    Circle_mode{.requested = rhino_circle_mode_center, .mode = CArgsRhinoGetCircle::center, .acquire = RhinoGetCircleCenterRadius},
    Circle_mode{.requested = rhino_circle_mode_two_point, .mode = CArgsRhinoGetCircle::twopt, .acquire = RhinoGetCircle2Point},
    Circle_mode{.requested = rhino_circle_mode_three_point, .mode = CArgsRhinoGetCircle::threept, .acquire = RhinoGetCircle3Point},
    Circle_mode{.requested = rhino_circle_mode_tan_tan_radius, .mode = CArgsRhinoGetCircle::ttr},
    Circle_mode{.requested = rhino_circle_mode_tan_tan_tan, .mode = CArgsRhinoGetCircle::ttt, .acquire = RhinoGetCircleTTT},
    Circle_mode{.requested = rhino_circle_mode_fit_points, .mode = CArgsRhinoGetCircle::fitpoints, .acquire = RhinoGetCircleFitPoints},
    Circle_mode{.requested = rhino_circle_mode_around_curve, .mode = CArgsRhinoGetCircle::around}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SETTINGS]

template <typename Target, typename Wire, typename Decode, typename Set, typename... Enable>
auto configure(Target& target, std::optional<const Wire&> requested, Decode decode, Set set, Enable... enable) -> std::expected<void, values::Rhino_error> {
    return decode_optional(requested, decode).transform([&](auto&& decoded) {
        std::ranges::for_each(decoded, [&](auto& value) {
            std::invoke(set, target, value);
            (std::invoke(enable, target, TRUE), ...);
        });
    });
}

auto prompt(const rhino_text& text, auto set) -> std::expected<void, values::Rhino_error> {
    return text.count == 0UZ ? all<values::Rhino_error>() : values::terminated_text(text).transform([&](const ON_wString& wide) { std::invoke(set, wide.Array()); });
}

template <typename Args, typename... Rows>
auto prompts(Args& args, const Rows&... rows) -> std::expected<void, values::Rhino_error> {
    return each(std::array{rows...}, [&](const auto& row) {
        const auto& [text, set] = row;
        return prompt(text, std::bind_front(set, &args));
    });
}

auto direction_of(const rhino_vector& value) -> std::expected<ON_3dVector, values::Rhino_error> {
    return data::outcomes::filled(std::bit_cast<ON_3dVector>(value), values::Rhino_error::invalid, &ON_3dVector::IsNotZero);
}

template <typename Args>
auto radial(Args& args, const rhino_radial_request& request, void (Args::*size)(double)) -> std::expected<void, values::Rhino_error> {
    const auto positive_count = [](std::int32_t value) { return require(value > 0, values::Rhino_error::out_of_range).transform([=] { return value; }); };
    return all(configure(args, borrowed(request.default_size), values::positive, size),
        configure(args, borrowed(request.degree), positive_count, &Args::SetDegree),
        configure(args, borrowed(request.point_count), positive_count, &Args::SetPointCount),
        prompt(request.radius_prompt, [&](const wchar_t* text) { args.SetRadiusPrompt(text); }))
        .transform([&] {
            std::ranges::for_each(borrowed(request.allow_deformable), [&](bool value) { args.SetAllowDeformable(value); });
            std::ranges::for_each(borrowed(request.deformable), [&](bool value) { args.SetDeformable(value); });
            std::ranges::for_each(borrowed(request.use_active_layer_linetype), [&](bool value) { args.SetUseActiveLayerLinetype(value); });
        });
}

// --- [ANSWERS]

auto answered(CRhinoCommand::result result, decltype(rhino_shape_answer::data) data = {}) -> rhino_shape_answer {
    return {.data = data, .result = static_cast<std::int32_t>(result), .degree = 0, .point_count = 0, .mode = {}, .deformable = false, .reserved = {}};
}

auto answered(const auto& args, decltype(rhino_shape_answer::data) data, decltype(rhino_shape_answer::mode) mode) -> rhino_shape_answer {
    return {
        .data = data,
        .result = static_cast<std::int32_t>(CRhinoCommand::success),
        .degree = args.Degree(),
        .point_count = args.PointCount(),
        .mode = mode,
        .deformable = args.Deformable() != 0,
        .reserved = {}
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

// --- [SHAPES]

auto radial_document(const CRhinoDoc& document) -> std::expected<void, values::Rhino_error> {
    const auto* const view = RhinoApp().ActiveView();
    return require(!document.IsHeadless(), values::Rhino_error::unsupported).and_then([&] {
        return require(view != nullptr && view->DocumentRuntimeSerialNumber() == document.RuntimeSerialNumber(), values::Rhino_error::mismatched);
    });
}

auto arc(const rhino_shape_request& request, const CRhinoDoc& document) -> std::expected<rhino_shape_answer, values::Rhino_error> {
    const auto& stated = request.data.arc;
    CArgsRhinoGetArc args;
    const bool use_default = stated.mode == rhino_arc_mode_default;
    const auto mode = use_default ? data::outcomes::find(arcs, args.ArcMode(), &Arc_mode::mode) : data::outcomes::find(arcs, stated.mode, &Arc_mode::requested);
    return data::outcomes::present(mode, values::Rhino_error::invalid)
        .and_then([&](const Arc_mode& construction) {
            args.SetArcMode(construction.mode);
            return prompt(request.prompt, std::bind_front(construction.prompt, &args));
        })
        .and_then([&] {
            return all(radial(args, stated.radial, &CArgsRhinoGetArc::SetDefaultRadius),
                prompts(args,
                    std::pair{stated.center_prompt, &CArgsRhinoGetArc::SetCenterPrompt},
                    std::pair{stated.end_prompt, &CArgsRhinoGetArc::SetEndPrompt},
                    std::pair{stated.end_angle_prompt, &CArgsRhinoGetArc::SetEndAnglePrompt},
                    std::pair{stated.point_on_arc_prompt, &CArgsRhinoGetArc::SetPointOnArcPrompt},
                    std::pair{stated.direction_prompt, &CArgsRhinoGetArc::SetDirectionPrompt}),
                configure(args, borrowed(stated.radial.first), values::point_of, &CArgsRhinoGetArc::SetPoint1),
                configure(args, borrowed(stated.radial.second), values::point_of, &CArgsRhinoGetArc::SetPoint2),
                configure(args, borrowed(stated.radial.third), values::point_of, &CArgsRhinoGetArc::SetPoint3, &CArgsRhinoGetArc::SetUsePoint3),
                configure(args, borrowed(stated.normal), direction_of, &CArgsRhinoGetArc::SetNormal),
                configure(args, borrowed(stated.angle), values::valid, &CArgsRhinoGetArc::SetAngle));
        })
        .and_then([&] {
            std::ranges::for_each(borrowed(stated.accept_number), [&](bool value) { args.SetAcceptNumber(value); });
            ON_Arc made;
            const auto encode = [&](CRhinoCommand::result result) {
                const auto reported = data::outcomes::find(arcs, args.ArcMode(), &Arc_mode::mode).transform(&Arc_mode::requested).value_or(rhino_arc_mode_default);
                return answer(result, made, [&](const ON_Arc& geometry) { return answered(args, {.arc = values::arc_record(geometry)}, {.arc = reported}); });
            };
            const auto construct = [&] {
                const bool interior_second = stated.mode == rhino_arc_mode_start_mid_end;
                const auto& interior = interior_second ? args.Point2() : args.Point3();
                const auto& end = interior_second ? args.Point3() : args.Point2();
                return encode(made.Create(args.Point1(), interior, end) ? CRhinoCommand::success : CRhinoCommand::failure);
            };
            const bool supplied = (stated.mode == rhino_arc_mode_start_mid_end || stated.mode == rhino_arc_mode_start_end_mid) && args.UsePoint1() && args.UsePoint2() && args.UsePoint3()
                                  && stated.normal == nullptr && stated.angle == nullptr;
            return supplied ? construct() : radial_document(document).and_then([&] { return encode(RhinoGetArc(args, made)); });
        });
}

auto circle(const rhino_shape_request& request, const CRhinoDoc& document) -> std::expected<rhino_shape_answer, values::Rhino_error> {
    const auto& stated = request.data.circle;
    std::expected<void, values::Rhino_error> feedback;
    CArgsRhinoGetCircle args;
    const auto mode = data::outcomes::find(circles, stated.mode, &Circle_mode::requested);
    return all(radial(args, stated.radial, &CArgsRhinoGetCircle::SetDefaultSize),
        require(stated.mode == rhino_circle_mode_default || mode, values::Rhino_error::invalid),
        prompts(args,
            std::pair{request.prompt, &CArgsRhinoGetCircle::SetPrompt0},
            std::pair{stated.second_prompt, &CArgsRhinoGetCircle::SetPrompt1},
            std::pair{stated.third_prompt, &CArgsRhinoGetCircle::SetPrompt2},
            std::pair{stated.diameter_prompt, &CArgsRhinoGetCircle::SetDiameterPrompt}),
        configure(args, borrowed(stated.radial.first), values::point_of, &CArgsRhinoGetCircle::SetPoint0, &CArgsRhinoGetCircle::SetUsePoint0),
        configure(args, borrowed(stated.radial.second), values::point_of, &CArgsRhinoGetCircle::SetPoint1, &CArgsRhinoGetCircle::SetUsePoint1),
        configure(args, borrowed(stated.radial.third), values::point_of, &CArgsRhinoGetCircle::SetPoint2),
        configure(args, borrowed(stated.plane), values::plane_of, &CArgsRhinoGetCircle::SetPlane, &CArgsRhinoGetCircle::SetUsePlane))
        .and_then([&] -> std::expected<rhino_shape_answer, values::Rhino_error> {
            std::ranges::for_each(borrowed(stated.vertical_circle), [&](bool value) { args.SetVerticalCircle(value); });
            const bool supplied = stated.mode == rhino_circle_mode_three_point && args.UsePoint0() && args.UsePoint1() && stated.radial.third != nullptr && !args.UsePlane() && !args.VerticalCircle();
            const auto encoded = [&](CRhinoCommand::result result, const ON_Circle& made, rhino_circle_mode reported) {
                return answer(result, made, [&](const ON_Circle& geometry) { return answered(args, {.circle = values::circle_record(geometry)}, {.circle = reported}); });
            };
            const auto given = [&] {
                ON_Circle made;
                const bool defined = made.Create(args.Point0(), args.Point1(), args.Point2());
                return encoded(defined ? CRhinoCommand::success : CRhinoCommand::failure, made, stated.mode);
            };
            const auto ask = [&] {
                return radial_document(document).and_then([&] {
                    std::ranges::for_each(borrowed(stated.use_diameter), [&](bool value) { args.SetUseDiameterMode(value); });
                    const auto use_size =
                        borrowed(stated.use_default_size).transform([](bool use) { return use; }).or_else([&] { return stated.radial.default_size != nullptr ? std::optional{true} : std::nullopt; });
                    std::ranges::for_each(use_size, [&](bool use) { args.SetUseDefaultSize(use); });
                    std::ranges::for_each(borrowed(stated.enable_vertical_circle), [&](bool value) { args.EnableVerticalCircleOption(value); });
                    const auto draw = [&](const ON_Circle& shown) {
                        feedback = feedback.and_then([&] {
                            return values::contain(std::expected<void, values::Rhino_error>{std::unexpect, values::Rhino_error::failed}, [&] {
                                const auto wire = values::circle_record(shown);
                                const auto outcome = values::outcome_of(stated.preview.update(stated.preview.context, &wire));
                                return !outcome && outcome.error() != values::Rhino_error::declined ? outcome : std::expected<void, values::Rhino_error>{};
                            });
                        });
                    };
                    args.SetDynamicCircleCallback(stated.preview.update != nullptr ? std::function<void(const ON_Circle&)>{draw} : nullptr);
                    ON_Circle made;
                    auto* const acquire = mode ? mode->acquire : &RhinoGetCircle;
                    std::ranges::for_each(mode, [&](const Circle_mode& chosen) { args.SetCircleType(chosen.mode); });
                    const auto result = acquire(args, made);
                    args.SetDynamicCircleCallback({});
                    const auto reported = acquire == RhinoGetCircle
                                              ? data::outcomes::find(circles, args.GetCircleType(), &Circle_mode::mode).transform(&Circle_mode::requested).value_or(rhino_circle_mode_default)
                                              : stated.mode;
                    return feedback.and_then([&] { return encoded(result, made, reported); });
                });
            };
            return supplied ? given() : ask();
        });
}

auto prepare(CRhinoGet& getter, const rhino_shape_request& request, const auto& stated) -> void {
    getter.SetDocument(request.document);
    getter.AcceptNothing(stated.accept_nothing ? TRUE : FALSE);
    getter.EnableTransparentCommands(stated.transparent_commands ? TRUE : FALSE);
}

auto frame(const rhino_shape_request& request) -> std::expected<rhino_shape_answer, values::Rhino_error> {
    const auto& stated = request.data.frame;
    CRhinoGetFrameOnObject getter;
    prepare(getter, request, stated);
    return all(prompt(request.prompt, [&](const wchar_t* text) { getter.SetFramePrompt(text); }),
        require(stated.geometry != nullptr && getter.SetObjectOn(stated.geometry) != FALSE, values::Rhino_error::mismatched))
        .and_then([&] {
            const auto got = getter.GetFrame();
            return answer<CRhinoGet::frame>(
                getter, got, [&] -> const ON_Plane& { return getter.Frame(); }, [](const ON_Plane& plane) static { return answered(CRhinoCommand::success, {.frame = values::plane_record(plane)}); });
        });
}

auto direction(const rhino_shape_request& request) -> std::expected<rhino_shape_answer, values::Rhino_error> {
    const auto& stated = request.data.direction;
    CRhinoGetDirection getter;
    prepare(getter, request, stated);
    return all(prompt(request.prompt, [&](const wchar_t* text) { getter.SetCommandPrompt(text); }),
        prompt(stated.second_prompt, [&](const wchar_t* text) { getter.SetSecondPrompt(text); }),
        configure(getter, borrowed(stated.base), values::point_of, &CRhinoGetDirection::SetBase),
        configure(getter, borrowed(stated.initial), direction_of, &CRhinoGetDirection::SetDefault))
        .and_then([&] {
            const auto got = getter.GetDirection();
            return answer<CRhinoGet::direction>(
                getter, got, [&] { return getter.Direction(); }, [](const ON_3dVector& value) static { return answered(CRhinoCommand::success, {.direction = std::bit_cast<rhino_vector>(value)}); });
        });
}

}

extern "C" rhino_status rhino_shape_get(const rhino_shape_request* request, rhino_shape_answer* answer) noexcept {
    return values::boundary(
        borrowed(answer),
        [](const rhino_shape_request& stated) {
            return values::document_of(stated.document).and_then([&](CRhinoDoc& document) {
                return values::visit_enumerator(stated.kind,
                    Overloaded{
                        [&](magic_enum::enum_constant<rhino_shape_getter_kind_arc>) { return arc(stated, document); },
                        [&](magic_enum::enum_constant<rhino_shape_getter_kind_circle>) { return circle(stated, document); },
                        [&](magic_enum::enum_constant<rhino_shape_getter_kind_frame>) { return frame(stated); },
                        [&](magic_enum::enum_constant<rhino_shape_getter_kind_direction>) { return direction(stated); }
                    });
            });
        },
        borrowed(request));
}

}
