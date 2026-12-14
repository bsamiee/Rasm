#include <algorithm>
#include <array>
#include <bit>
#include <expected>
#include <optional>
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

constexpr Correspondence crossing_kinds{
    Row{.encoded = ON_SSX_EVENT::TYPE::transverse, .decoded = rasm_rhino_surface_crossing_kind_transverse},
    Row{.encoded = ON_SSX_EVENT::TYPE::tangent, .decoded = rasm_rhino_surface_crossing_kind_tangent},
    Row{.encoded = ON_SSX_EVENT::TYPE::overlap, .decoded = rasm_rhino_surface_crossing_kind_overlap},
    Row{.encoded = ON_SSX_EVENT::TYPE::transverse_point, .decoded = rasm_rhino_surface_crossing_kind_transverse_point},
    Row{.encoded = ON_SSX_EVENT::TYPE::tangent_point, .decoded = rasm_rhino_surface_crossing_kind_tangent_point},
};

auto crossing_of(const ON_SSX_EVENT& event, int curve_index) -> rasm_rhino_surface_crossing {
    const bool is_point = event.IsPointEvent();
    return {
        .point = is_point ? std::bit_cast<rasm_rhino_point>(event.m_point3d) : rasm_rhino_point{},
        .uv_a = is_point ? rasm_rhino_vector2d{.x = event.m_pointA.x, .y = event.m_pointA.y} : rasm_rhino_vector2d{},
        .uv_b = is_point ? rasm_rhino_vector2d{.x = event.m_pointB.x, .y = event.m_pointB.y} : rasm_rhino_vector2d{},
        .kind = crossing_kinds.decode(event.m_type).value_or(rasm_rhino_surface_crossing_kind_unknown),
        .curve_index = event.IsCurveEvent() ? curve_index : -1,
    };
}

auto intersection(const ON_Surface& first,
    const ON_Surface& second,
    const rasm_rhino_surface_intersection& options,
    std::invocable<std::span<const rasm_rhino_surface_crossing>> auto receive,
    ON_SimpleArray<ON_Curve*>& curves) -> std::expected<void, Refusal> {
    const auto limit = [](bool restricted, const rasm_rhino_interval& span) static { return restricted ? std::optional{std::bit_cast<ON_Interval>(span)} : std::nullopt; };
    const std::array limits{limit(options.a.restrict_u, options.a.u), limit(options.a.restrict_v, options.a.v), limit(options.b.restrict_u, options.b.u), limit(options.b.restrict_v, options.b.v)};
    return require(ON_IsValidPositiveNumber(options.tolerance) && ON_IsValid(options.overlap) && ON_IsValid(options.fitting) && (options.overlap <= 0.0 || options.overlap >= options.tolerance)
                       && std::ranges::all_of(limits, [](const std::optional<ON_Interval>& held) static { return !held || held->IsIncreasing(); }),
        Refusal::invalid)
        .and_then([&] {
            constexpr auto address = [](const std::optional<ON_Interval>& held) static { return held ? &*held : nullptr; };
            const auto& [a_u, a_v, b_u, b_v] = limits;
            ON_ClassArray<ON_SSX_EVENT> crossings;
            const auto count = first.IntersectSurface(&second, crossings, options.tolerance, options.overlap, options.fitting, address(a_u), address(a_v), address(b_u), address(b_v));
            const bool complete = count == crossings.Count() && std::ranges::all_of(crossings, [](const ON_SSX_EVENT& event) static {
                return !event.IsCurveEvent() || (event.m_curve3d != nullptr && event.m_curveA != nullptr && event.m_curveB != nullptr);
            });
            return require(complete, Refusal::failed).transform([&] {
                ON_SimpleArray<ON_Curve*> output;
                std::vector<rasm_rhino_surface_crossing> rows;
                rows.reserve(crossings.UnsignedCount());
                std::ranges::for_each(crossings, [&](const ON_SSX_EVENT& event) {
                    const std::array held{event.m_curve3d, event.m_curveA, event.m_curveB};
                    rows.push_back(crossing_of(event, output.Count()));
                    output.Append(event.IsCurveEvent() ? static_cast<int>(held.size()) : 0, held.data());
                });
                receive(rows);
                std::ranges::for_each(crossings | std::views::filter(&ON_SSX_EVENT::IsCurveEvent), [](ON_SSX_EVENT& event) static { event.m_curve3d = event.m_curveA = event.m_curveB = nullptr; });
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
