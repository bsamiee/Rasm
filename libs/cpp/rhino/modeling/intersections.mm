#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <algorithm>
#include <array>
#include <bit>
#include <expected>
#include <limits>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/core/status.hpp"
#include "rhino/modeling/modeling.h"

namespace rasm::rhino::modeling {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto crossing_kind(ON_SSX_EVENT::TYPE kind) -> rasm_rhino_surface_crossing_kind {
    using enum ON_SSX_EVENT::TYPE;
    switch (kind) {
    case transverse:
        return rasm_rhino_surface_crossing_kind_transverse;
    case tangent:
        return rasm_rhino_surface_crossing_kind_tangent;
    case overlap:
        return rasm_rhino_surface_crossing_kind_overlap;
    case transverse_point:
        return rasm_rhino_surface_crossing_kind_transverse_point;
    case tangent_point:
        return rasm_rhino_surface_crossing_kind_tangent_point;
    case unset:
    case unknown:
    case none:
        return rasm_rhino_surface_crossing_kind_unknown;
    }
    return rasm_rhino_surface_crossing_kind_unknown;
}

auto intersection(const ON_Surface& first,
    const ON_Surface& second,
    const rasm_rhino_surface_intersection& options,
    std::invocable<std::span<const rasm_rhino_surface_crossing>> auto receive,
    ON_SimpleArray<ON_Curve*>& curves) -> std::expected<void, Refusal> {
    const auto au = std::bit_cast<ON_Interval>(options.a.u);
    const auto av = std::bit_cast<ON_Interval>(options.a.v);
    const auto bu = std::bit_cast<ON_Interval>(options.b.u);
    const auto bv = std::bit_cast<ON_Interval>(options.b.v);
    return require(ON_IsValidPositiveNumber(options.tolerance) && ON_IsValid(options.overlap) && ON_IsValid(options.fitting) && (options.overlap <= 0.0 || options.overlap >= options.tolerance)
                       && (!options.a.restrict_u || au.IsIncreasing()) && (!options.a.restrict_v || av.IsIncreasing()) && (!options.b.restrict_u || bu.IsIncreasing())
                       && (!options.b.restrict_v || bv.IsIncreasing()),
        Refusal::invalid)
        .and_then([&] {
            ON_ClassArray<ON_SSX_EVENT> crossings;
            const auto count = first.IntersectSurface(&second,
                crossings,
                options.tolerance,
                options.overlap,
                options.fitting,
                options.a.restrict_u ? &au : nullptr,
                options.a.restrict_v ? &av : nullptr,
                options.b.restrict_u ? &bu : nullptr,
                options.b.restrict_v ? &bv : nullptr);
            auto curve_events = crossings | std::views::filter(&ON_SSX_EVENT::IsCurveEvent);
            const auto curve_count = std::ranges::distance(curve_events);
            ON_SimpleArray<ON_Curve*> output;
            std::vector<rasm_rhino_surface_crossing> rows;
            return require(
                count == crossings.Count() && std::ranges::all_of(curve_events, [](const ON_SSX_EVENT& event) { return event.m_curveA && event.m_curveB && event.m_curve3d; }), Refusal::failed)
                .and_then([&] { return require(curve_count <= std::numeric_limits<int>::max() / 3, Refusal::out_of_range); })
                .and_then([&] { return require(curve_count == 0 || output.Reserve(3U * static_cast<std::size_t>(curve_count)), Refusal::out_of_memory); })
                .transform([&] {
                    rows.reserve(crossings.UnsignedCount());
                    int offset{};
                    std::ranges::for_each(crossings, [&](const ON_SSX_EVENT& event) {
                        const auto kind = crossing_kind(event.m_type);
                        const bool is_point = event.IsPointEvent();
                        const auto raised_3d = is_point ? std::bit_cast<rasm_rhino_point>(event.m_point3d) : rasm_rhino_point{};
                        const auto [u_a, v_a] = is_point ? std::array{event.m_pointA.x, event.m_pointA.y} : std::array{0.0, 0.0};
                        const auto [u_b, v_b] = is_point ? std::array{event.m_pointB.x, event.m_pointB.y} : std::array{0.0, 0.0};
                        rows.push_back({
                            .point = raised_3d,
                            .uv_a = {.x = u_a, .y = v_a},
                            .uv_b = {.x = u_b, .y = v_b},
                            .kind = kind,
                            .curve_index = event.IsCurveEvent() ? std::exchange(offset, offset + 3) : -1,
                        });
                    });
                    receive(rows);
                    std::ranges::for_each(curve_events, [&](ON_SSX_EVENT& event) {
                        output.Append(std::exchange(event.m_curve3d, nullptr));
                        output.Append(std::exchange(event.m_curveA, nullptr));
                        output.Append(std::exchange(event.m_curveB, nullptr));
                    });
                    curves = std::move(output);
                });
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_modeling_surfaces_intersect(
    const void* first, const void* second, const rasm_rhino_surface_intersection* options, void* context, rasm_rhino_surface_crossings_receive receive, void* curves) noexcept {
    return boundary(
        [=](const rasm_rhino_surface_intersection& configuration, ON_SimpleArray<ON_Curve*>& out) {
            return require(context != nullptr && receive != nullptr, Refusal::invalid).and_then([&] {
                const auto send = [context, receive](std::span<const rasm_rhino_surface_crossing> rows) { receive(context, rows.data(), rows.size()); };
                return build_from([&](const ON_Surface& source, const ON_Surface& target) { return intersection(source, target, configuration, send, out); },
                    geometry_of<ON_Surface>(first),
                    geometry_of<ON_Surface>(second));
            });
        },
        borrowed(options),
        borrowed(static_cast<ON_SimpleArray<ON_Curve*>*>(curves)));
}

}
