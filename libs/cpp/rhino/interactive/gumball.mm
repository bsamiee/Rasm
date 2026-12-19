#include "rhino/interactive/gumball.h"

#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#include "rhino/interactive/gestures/handles.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/buffers.h"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/geometry.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"

namespace rhino::interactive::gumball {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::tuple scales{
    &CRhinoGumballFrame::SetScaleFromLight,
    &CRhinoGumballFrame::SetScaleFromHatch,
    &CRhinoGumballFrame::SetScaleFromCurve,
    &CRhinoGumballFrame::SetScaleFromAnnotation,
    &CRhinoGumballFrame::SetScaleFromClippingPlane,
    &CRhinoGumballFrame::SetScaleFromBrepObject,
    &CRhinoGumballFrame::SetScaleFromSubDObject,
    &CRhinoGumballFrame::SetScaleFromExtrusionObject,
    &CRhinoGumballFrame::SetScaleFromMeshObject,
    &CRhinoGumballFrame::SetScaleFromMorphControlObject
};

constexpr std::uint32_t uvn_controls = rhino_gumball_control_flags_relocate
                                       | rhino_gumball_control_flags_menu
                                       | rhino_gumball_control_flags_translate_xy
                                       | rhino_gumball_control_flags_translate_yz
                                       | rhino_gumball_control_flags_translate_zx;

constexpr std::array controls{
    values::Row{.encoded = rhino_gumball_control_flags_relocate, .decoded = &CRhinoGumballAppearance::m_bEnableRelocate},
    values::Row{.encoded = rhino_gumball_control_flags_menu, .decoded = &CRhinoGumballAppearance::m_bEnableMenu},
    values::Row{.encoded = rhino_gumball_control_flags_translate_x, .decoded = &CRhinoGumballAppearance::m_bEnableXTranslate},
    values::Row{.encoded = rhino_gumball_control_flags_translate_y, .decoded = &CRhinoGumballAppearance::m_bEnableYTranslate},
    values::Row{.encoded = rhino_gumball_control_flags_translate_z, .decoded = &CRhinoGumballAppearance::m_bEnableZTranslate},
    values::Row{.encoded = rhino_gumball_control_flags_translate_xy, .decoded = &CRhinoGumballAppearance::m_bEnableXYTranslate},
    values::Row{.encoded = rhino_gumball_control_flags_translate_yz, .decoded = &CRhinoGumballAppearance::m_bEnableYZTranslate},
    values::Row{.encoded = rhino_gumball_control_flags_translate_zx, .decoded = &CRhinoGumballAppearance::m_bEnableZXTranslate},
    values::Row{.encoded = rhino_gumball_control_flags_rotate_x, .decoded = &CRhinoGumballAppearance::m_bEnableXRotate},
    values::Row{.encoded = rhino_gumball_control_flags_rotate_y, .decoded = &CRhinoGumballAppearance::m_bEnableYRotate},
    values::Row{.encoded = rhino_gumball_control_flags_rotate_z, .decoded = &CRhinoGumballAppearance::m_bEnableZRotate},
    values::Row{.encoded = rhino_gumball_control_flags_scale_x, .decoded = &CRhinoGumballAppearance::m_bEnableXScale},
    values::Row{.encoded = rhino_gumball_control_flags_scale_y, .decoded = &CRhinoGumballAppearance::m_bEnableYScale},
    values::Row{.encoded = rhino_gumball_control_flags_scale_z, .decoded = &CRhinoGumballAppearance::m_bEnableZScale},
    values::Row{.encoded = rhino_gumball_control_flags_extrude_x, .decoded = &CRhinoGumballAppearance::m_bEnableXExtrude},
    values::Row{.encoded = rhino_gumball_control_flags_extrude_y, .decoded = &CRhinoGumballAppearance::m_bEnableYExtrude},
    values::Row{.encoded = rhino_gumball_control_flags_extrude_z, .decoded = &CRhinoGumballAppearance::m_bEnableZExtrude}
};

static_assert(controls.size() + 1U == magic_enum::enum_count<rhino_gumball_control_flags, magic_enum::as_flags<>>());

auto frame_of(const rhino_gumball_frame& requested, std::span<const rhino_vector> directions) -> std::expected<CRhinoGumballFrame, values::Rhino_error> {
    const auto vector_of = [](const rhino_vector& vector) { return std::bit_cast<ON_3dVector>(vector); };
    const ON_3dVector distance = vector_of(requested.scale_grip_distance);
    return values::require(requested.scale_mode >= 0 && requested.scale_mode <= axes + 1 && distance.IsValid() && (directions.empty() || directions.size() >= compass), values::Rhino_error::invalid)
        .and_then([&] {
            return values::build_from(
                [&](const ON_Plane& plane, const ON_SimpleArray<ON_3dVector>& spokes) {
                    CRhinoGumballFrame frame;
                    return values::require(
                        frame.SetFromPlane(plane)
                            && (directions.empty()
                                || (frame.SetUvnDirections(vector_of(directions[0]), vector_of(directions[1]), vector_of(directions[2]), vector_of(directions[3]), vector_of(directions[4]))
                                    && frame.SetUvnExtraordinaryDirections(spokes) == (directions.size() > compass))),
                        values::Rhino_error::invalid)
                        .transform([&] {
                            frame.m_scale_grip_distance = distance;
                            frame.m_scale_mode = requested.scale_mode;
                            return std::move(frame);
                        });
                },
                values::plane_of(requested.plane),
                values::simple_array_of(directions | std::views::drop(compass), vector_of));
        });
}

auto box_in(const ON_Plane& plane, const std::vector<std::reference_wrapper<const CRhinoObject>>& objects) -> ON_BoundingBox {
    ON_Xform to_plane;
    const auto grow = [&to_plane](ON_BoundingBox box, const CRhinoObject& object) {
        object.GetTightBoundingBox(box, true, &to_plane);
        return box;
    };
    return to_plane.ChangeBasis(ON_Plane::World_xy, plane) ? std::ranges::fold_left(objects, ON_BoundingBox::EmptyBoundingBox, grow) : ON_BoundingBox::EmptyBoundingBox;
}

template <typename Kind, typename... Tolerance>
auto set_scale_by(CRhinoGumballFrame& frame, const CRhinoObject& object, double tolerance, bool (CRhinoGumballFrame::*set)(const ON_Plane&, const Kind&, Tolerance...)) -> bool {
    const ON_Object* const held = std::derived_from<Kind, CRhinoObject> ? static_cast<const ON_Object*>(&object) : object.Geometry();
    const Kind* const kind = Kind::Cast(held);
    return kind != nullptr && (frame.*set)(ON_Plane{frame.m_plane}, *kind, static_cast<Tolerance>(tolerance)...);
}

auto set_scale(CRhinoGumballFrame& frame, const std::vector<std::reference_wrapper<const CRhinoObject>>& objects, double tolerance, std::invocable<const ON_Plane&> auto measure) -> void {
    const bool needed = frame.m_scale_grip_distance.IsZero() && !objects.empty();
    const bool measured = needed && objects.size() == 1U && std::apply([&](auto... set) { return (... || set_scale_by(frame, objects.front(), tolerance, set)); }, scales);
    const auto unmeasured = [&] { return needed && !measured ? std::optional{measure(frame.m_plane)} : std::nullopt; };
    std::ranges::for_each(unmeasured(), [&frame](const ON_BoundingBox& box) { return frame.SetScaleFromBoundingBox(ON_Plane{frame.m_plane}, box); });
}

auto frame_for(const CRhinoDoc& document, const std::vector<std::reference_wrapper<const CRhinoObject>>& objects, std::optional<ON_Plane> stated)
    -> std::expected<rhino_gumball_frame, values::Rhino_error> {
    CRhinoGumballFrame seeded;
    const bool single = !stated && objects.size() == 1U;
    const auto special = values::borrowed(single ? CRhinoMorphControl::Cast(&objects.front().get()) : nullptr).and_then([&](const CRhinoMorphControl& held) {
        return seeded.SetFromMorphControlObject(held, document.AbsoluteTolerance()) ? std::optional{encode(seeded)} : std::nullopt;
    });
    const auto around = !stated && objects.size() > 1U ? std::optional{box_in(ON_Plane::World_xy, objects)} : std::nullopt;
    const auto plane_for = [&] {
        return values::require(stated || !objects.empty(), values::Rhino_error::invalid).and_then([&] {
            return values::check(stated   ? *stated
                                 : around ? ON_Plane{around->Center(), ON_3dVector::XAxis, ON_3dVector::YAxis}
                                          : objects.front().get().ObjectFrame(ON_COMPONENT_INDEX::WholeObject, CRhinoObject::objectframe_standard));
        });
    };
    const auto measure = [&](const ON_Plane& plane) {
        const ON_3dVector origin{plane.origin};
        return around ? ON_BoundingBox{around->m_min - origin, around->m_max - origin} : box_in(plane, objects);
    };
    return special ? std::expected<rhino_gumball_frame, values::Rhino_error>{*special} : plane_for().and_then([&](const ON_Plane& plane) {
        CRhinoGumballFrame frame;
        return values::require(frame.SetFromPlane(plane), values::Rhino_error::invalid).transform([&] {
            set_scale(frame, objects, document.AbsoluteTolerance(), measure);
            return encode(frame);
        });
    });
}

auto objects_of(const CRhinoDoc& document, std::span<const rhino_uuid> ids) -> std::expected<std::vector<std::reference_wrapper<const CRhinoObject>>, values::Rhino_error> {
    return values::traverse(ids, [serial = document.RuntimeSerialNumber()](const rhino_uuid& id) { return values::object_of(rhino_object{.document = serial, .id = id}); });
}

// --- [APPEARANCE]

auto appearance_of(const rhino_gumball_appearance& requested, std::span<const rhino_vector> directions) -> std::expected<CRhinoGumballAppearance, values::Rhino_error> {
    return values::require(std::popcount(requested.extend_axes) <= 1 && std::bit_width(requested.cut_axes | requested.extend_axes) <= axes, values::Rhino_error::invalid)
        .and_then([&requested] { return values::flag_set_of(requested.controls); })
        .transform([&](rhino_gumball_control_flags stated) {
            const bool uvn = !directions.empty();
            const std::uint32_t shown = uvn ? stated & uvn_controls : stated;
            CRhinoGumballAppearance appearance;
            std::ranges::for_each(controls, [&](const auto& row) { appearance.*row.decoded = (shown & row.encoded) != 0U; });
            appearance.m_iCutAxis = static_cast<std::int8_t>(uvn ? 0U : requested.cut_axes);
            appearance.m_iExtendAxis = uvn || requested.extend_axes == 0U ? -1 : static_cast<std::int8_t>(std::countr_zero(requested.extend_axes));
            appearance.m_nEnableFreeTranslate = requested.free_translate;
            appearance.m_colors.m_xcolor = values::color_of(requested.x_axis_color);
            appearance.m_colors.m_ycolor = values::color_of(requested.y_axis_color);
            appearance.m_colors.m_zcolor = values::color_of(requested.z_axis_color);
            appearance.m_colors.m_menubuttoncolor = values::color_of(requested.menu_ball_color);
            appearance.m_sizes.m_gumball_radius = requested.sizes.radius;
            appearance.m_sizes.m_gumball_tip_length = requested.sizes.tip_length;
            appearance.m_sizes.m_gumball_tip_width = requested.sizes.tip_width;
            appearance.m_sizes.m_gumball_tail_size = requested.sizes.scale_handle_size;
            appearance.m_sizes.m_gumball_ptran_dist = requested.sizes.plane_location;
            appearance.m_sizes.m_gumball_ptran_size = requested.sizes.plane_size;
            appearance.m_sizes.m_axis_thickness = requested.sizes.axis_thickness;
            appearance.m_sizes.m_arc_thickness = requested.sizes.arc_thickness;
            appearance.m_sizes.m_menu_dist = requested.sizes.menu_ball_location;
            appearance.m_sizes.m_menu_size = requested.sizes.menu_ball_size;
            appearance.m_sizes.m_gumball_ptran_angle = requested.sizes.plane_visibility_angle;
            appearance.m_sizes.m_extrude_ball_size = requested.sizes.extrude_ball_size;
            appearance.SetIsUvnGumball(uvn);
            return appearance;
        });
}

// --- [DRAGS]

auto options_of(const rhino_gumball& requested) -> std::expected<Drag_options, values::Rhino_error> {
    const auto options =
        [&](rhino_gumball_menu_flags menu, rhino_gumball_drag_kind kind, rhino_gumball_object_snap snap, rhino_gumball_drag_style style, std::optional<ON_Xform> before, ON_wString prompt) {
            const std::array increments{requested.move_step, requested.turn_step, requested.scale_step};
            const bool custom = std::ranges::any_of(increments, [](double step) static { return step > 0.0; }) || requested.direction_count != 0U || menu != rhino_gumball_menu_flags_none
                                || snap != rhino_gumball_object_snap_host || style != rhino_gumball_drag_style_host || requested.prefer_geometry;
            const Steps steps{
                .move = requested.move_step, .turn = requested.turn_step, .scale = requested.scale_step, .object_snap = snap, .style = style, .menu = menu, .prefer_geometry = requested.prefer_geometry
            };
            return values::require(std::ranges::all_of(increments, [](double step) static { return ON_IsValid(step) && step >= 0.0; }), values::Rhino_error::out_of_range)
                .and_then([&] { return values::require(kind != rhino_gumball_drag_kind_whole || !custom, values::Rhino_error::invalid); })
                .transform([&] {
                    return Drag_options{
                        .steps = kind == rhino_gumball_drag_kind_stepped ? std::optional{steps} : std::nullopt, .pre_transform = before, .prompt = std::move(prompt), .preview = requested.preview
                    };
                });
        };
    return values::build_from(options,
        values::flag_set_of(requested.menu),
        values::enumerator_of(requested.kind),
        values::enumerator_of(requested.object_snap),
        values::enumerator_of(requested.style),
        values::decode_optional(values::borrowed(requested.pre_transform), [](const rhino_xform& raw) { return values::check(std::bit_cast<ON_Xform>(raw)); }),
        values::terminated_text(requested.prompt));
}

}

auto encode(const CRhinoGumballFrame& frame) -> rhino_gumball_frame {
    return rhino_gumball_frame{
        .plane = values::plane_record(frame.m_plane), .scale_grip_distance = std::bit_cast<rhino_vector>(frame.m_scale_grip_distance), .scale_mode = frame.m_scale_mode, .reserved = 0U
    };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rhino_status rhino_gumball_frame_read(uint32_t document, const rhino_uuid* _Nullable objects, size_t object_count, const rhino_plane* _Nullable plane, rhino_gumball_frame* frame) noexcept {
    return values::boundary(values::borrowed(frame), [document, objects, object_count, plane] {
        return values::require_main_thread().and_then([document] { return values::document_of(document); }).and_then([objects, object_count, plane](const CRhinoDoc& held) {
            return values::build_from(std::bind_front(frame_for, std::cref(held)),
                values::elements_of(objects, object_count).and_then(std::bind_front(objects_of, std::cref(held))),
                values::decode_optional(values::borrowed(plane), values::plane_of));
        });
    });
}

extern "C" rhino_status rhino_gumball_drag_run(const rhino_gumball* gumball, rhino_gumball_drag* drag, rhino_rows command_text) noexcept {
    return values::boundary(
        values::borrowed(drag),
        [command_text](const rhino_gumball& requested) {
            return values::require_main_thread().and_then([&] { return values::document_of(requested.document); }).and_then([&](CRhinoDoc& document) {
                const auto run =
                    [&](CRhinoGumballAppearance appearance, const Drag_options& options, CRhinoGumballFrame frame, const std::vector<std::reference_wrapper<const CRhinoObject>>& objects) {
                        const ON::active_space space = objects.empty() ? document.ActiveSpace() : objects.front().get().Attributes().m_space;
                        return values::require(!document.IsHeadless(), values::Rhino_error::unsupported)
                            .and_then([&] {
                                return values::require(
                                    std::ranges::all_of(objects, [space](const CRhinoObject& object) { return object.Attributes().m_space == space; }), values::Rhino_error::mismatched);
                            })
                            .and_then([&] {
                                set_scale(frame, objects, document.AbsoluteTolerance(), [&objects](const ON_Plane& plane) { return box_in(plane, objects); });
                                CRhinoGumball base{space};
                                frame.m_iExtendAxis = appearance.m_iExtendAxis;
                                base.m_frame = std::move(frame);
                                base.m_appearance = std::move(appearance);
                                return options.run(
                                    document, base, objects | std::views::transform([](const CRhinoObject& object) { return CRhinoObjRef{&object}; }) | std::ranges::to<std::vector>(), command_text);
                            });
                    };
                return values::elements_of(requested.directions, requested.direction_count).and_then([&](std::span<const rhino_vector> directions) {
                    return values::build_from(run,
                        appearance_of(requested.appearance, directions),
                        options_of(requested),
                        frame_of(requested.frame, directions),
                        values::elements_of(requested.objects, requested.object_count).and_then(std::bind_front(objects_of, std::cref(document))));
                });
            });
        },
        values::borrowed(gumball));
}

}
