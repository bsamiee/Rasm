#include "rhino/interactive/gumball/frames.hpp"

#include <algorithm>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/interactive/gumball/frames.h"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

namespace rhino::interactive::gumball {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FRAMES]

auto encode(const CRhinoGumballFrame& frame) -> rasm_rhino_gumball_frame {
    const ON_Plane& plane = frame.m_plane;
    return rasm_rhino_gumball_frame{
        .plane =
            {.origin = std::bit_cast<rasm_rhino_point>(plane.origin),
                .xaxis = std::bit_cast<rasm_rhino_vector>(plane.xaxis),
                .yaxis = std::bit_cast<rasm_rhino_vector>(plane.yaxis),
                .zaxis = std::bit_cast<rasm_rhino_vector>(plane.zaxis),
                .equation = {plane.plane_equation.x, plane.plane_equation.y, plane.plane_equation.z, plane.plane_equation.d}},
        .scale_grip_distance = std::bit_cast<rasm_rhino_vector>(frame.m_scale_grip_distance),
        .scale_mode = frame.m_scale_mode,
        .reserved = 0U
    };
}

auto frame_of(const rasm_rhino_gumball_frame& requested, std::span<const rasm_rhino_vector> directions) -> std::expected<CRhinoGumballFrame, values::Rhino_error> {
    const auto vector_of = [](const rasm_rhino_vector& vector) { return std::bit_cast<ON_3dVector>(vector); };
    const ON_3dVector distance = vector_of(requested.scale_grip_distance);
    return values::require(requested.scale_mode >= 0 && requested.scale_mode <= 4 && distance.IsValid() && (directions.empty() || directions.size() >= compass), values::Rhino_error::invalid)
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

namespace {

auto frame_for(const CRhinoDoc& document, const std::vector<std::reference_wrapper<const CRhinoObject>>& objects, std::optional<ON_Plane> stated)
    -> std::expected<rasm_rhino_gumball_frame, values::Rhino_error> {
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
    return special ? std::expected<rasm_rhino_gumball_frame, values::Rhino_error>{*special} : plane_for().and_then([&](const ON_Plane& plane) {
        CRhinoGumballFrame frame;
        return values::require(frame.SetFromPlane(plane), values::Rhino_error::invalid).transform([&] {
            set_scale(frame, objects, document.AbsoluteTolerance(), measure);
            return encode(frame);
        });
    });
}

}

// --- [OBJECTS]

auto objects_of(const CRhinoDoc& document, std::span<const rasm_rhino_uuid> ids) -> std::expected<std::vector<std::reference_wrapper<const CRhinoObject>>, values::Rhino_error> {
    return values::traverse(ids, [serial = document.RuntimeSerialNumber()](const rasm_rhino_uuid& id) { return values::object_of(rasm_rhino_object{.document = serial, .id = id}); });
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_gumball_frame_read(
    uint32_t document, const rasm_rhino_uuid* _Nullable objects, size_t object_count, const rasm_rhino_plane* _Nullable plane, rasm_rhino_gumball_frame* frame) noexcept {
    return values::boundary(values::borrowed(frame), [document, objects, object_count, plane] {
        return values::require(values::on_main_thread(), values::Rhino_error::declined)
            .and_then([document] { return values::document_of(document); })
            .and_then([objects, object_count, plane](const CRhinoDoc& held) {
                return values::build_from(std::bind_front(frame_for, std::cref(held)),
                    values::elements_of(objects, object_count).and_then(std::bind_front(objects_of, std::cref(held))),
                    values::decode_optional(values::borrowed(plane), values::plane_of));
            });
    });
}

}
