#include "paths.h"

#include <simd/common.h>
#include <simd/geometry.h>
#include <simd/logic.h>
#include <simd/matrix.h>
#include <simd/matrix_types.h>
#include <simd/types.h>
#include <simd/vector_make.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <tuple>

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto extended(const vector_curve& curve) -> bool {
    const simd_float2 start = curve.start;
    const simd_float2 end = curve.end;
    return simd_any(start != end) || simd_any(start != simd_float2(curve.start_control)) || simd_any(end != simd_float2(curve.end_control));
}

auto straight(const vector_curve& curve) -> bool {
    const simd_float2 start = curve.start;
    const simd_float2 chord = simd_float2(curve.end) - start;
    const simd_float2 leaving = simd_float2(curve.start_control) - start;
    const simd_float2 arriving = simd_float2(curve.end_control) - start;
    const float limit = 0x1p-20F * simd_length_squared(chord);
    const auto beside = [&](simd_float2 way) { return __builtin_fabsf(chord.x * way.y - chord.y * way.x) <= limit; };
    return limit > 0.0F && beside(leaving) && beside(arriving) && simd_dot(leaving, chord) >= 0.0F && simd_dot(chord - arriving, chord) >= 0.0F && simd_dot(arriving - leaving, chord) >= 0.0F;
}

auto placed(simd_float2 at, const simd_float3x3& matrix) -> simd_float3 {
    const simd_float3 depths{matrix.columns[0].z, matrix.columns[1].z, matrix.columns[2].z};
    const float steepness = simd_length_squared(depths.xy);
    const float missing = 0x1p-12F * simd_length(depths) - simd_dot(depths, simd_make_float3(at, 1.0F));
    const simd_float2 ahead = missing > 0.0F && steepness > 0.0F ? at + depths.xy * (missing / steepness) : at;
    return simd_mul(matrix, simd_make_float3(ahead, 1.0F));
}

auto length(const vector_curve& curve, const simd_float3x3& matrix) -> double {
    const std::array<simd_float3, 4> controls{placed(curve.start, matrix), placed(curve.start_control, matrix), placed(curve.end_control, matrix), placed(curve.end, matrix)};
    const auto& [start, start_control, end_control, end] = controls;
    const auto bent = [&] {
        constexpr simd_float8 middles{0.5F, 1.5F, 2.5F, 3.5F, 4.5F, 5.5F, 6.5F, 7.5F};
        constexpr std::array<simd_float2, 4> nodes{{{-0.8611363116F, 0.3478548451F}, {-0.3399810436F, 0.6521451549F}, {0.3399810436F, 0.6521451549F}, {0.8611363116F, 0.3478548451F}}};
        const auto speeds = [&](float node) {
            const simd_float8 t = 0.125F * (middles + 0.5F * node);
            const simd_float8 s = 1.0F - t;
            const auto place = [&](int lane) -> simd_float8 { return s * s * (s * start[lane] + 3.0F * t * start_control[lane]) + t * t * (3.0F * s * end_control[lane] + t * end[lane]); };
            const auto rate = [&](int lane) -> simd_float8 {
                return 3.0F * (s * s * (start_control[lane] - start[lane]) + 2.0F * s * t * (end_control[lane] - start_control[lane]) + t * t * (end[lane] - end_control[lane]));
            };
            const simd_float8 depth = place(2);
            const simd_float8 receding = rate(2) / depth;
            const simd_float8 x = (rate(0) - place(0) * receding) / depth;
            const simd_float8 y = (rate(1) - place(1) * receding) / depth;
            return simd_reduce_add(__builtin_elementwise_sqrt(x * x + y * y));
        };
        return 0.0625F * std::ranges::fold_left(nodes, 0.0F, [&](float sum, simd_float2 node) { return sum + node.y * speeds(node.x); });
    };
    return static_cast<double>(straight(curve) ? simd_distance(start.xy / start.z, end.xy / end.z) : bent());
}

}

void vector_paths_measure(const vector_curve* _Nullable const curves,
    const uint32_t curve_count,
    const vector_contour* _Nullable const contours,
    const uint32_t contour_count,
    const uint32_t first_contour,
    const simd_float3x3 transform,
    vector_span* _Nullable const spans) noexcept {
    struct Walk {
        double distance;
        std::uint32_t first;
        std::uint32_t last;
    };

    const auto path = std::views::counted(curves, std::ptrdiff_t{curve_count});
    const auto named = std::views::counted(contours, std::ptrdiff_t{contour_count});
    const auto first = std::min(first_contour, contour_count);
    const auto origin = first < contour_count ? named[first].first_curve : 0U;
    const auto count = first < contour_count ? named.back().first_curve + named.back().curve_count - origin : 0U;
    const auto measured = std::views::counted(spans, std::ptrdiff_t{count});
    std::ranges::for_each(std::views::iota(first, contour_count), [&](std::uint32_t index) {
        const auto& contour = named[index];
        const auto own = std::views::iota(contour.first_curve, contour.first_curve + contour.curve_count);
        const auto whole = std::ranges::fold_left(own, Walk{.distance = 0.0, .first = vector_none, .last = vector_none}, [&](const Walk& held, std::uint32_t at) {
            const bool drawn = extended(path[at]);
            measured[at - origin] = {.distance = static_cast<float>(held.distance), .whole = 0.0F, .contour = index, .previous = held.last, .next = vector_none};
            return Walk{.distance = held.distance + length(path[at], transform), .first = drawn && held.first == vector_none ? at : held.first, .last = drawn ? at : held.last};
        });
        const bool closed = contour.closed != 0U;
        std::ignore = std::ranges::fold_left(own | std::views::reverse, closed ? whole.first : uint32_t{vector_none}, [&](std::uint32_t next, std::uint32_t at) {
            auto& span = measured[at - origin];
            span.whole = static_cast<float>(whole.distance);
            span.previous = closed && span.previous == vector_none ? whole.last : span.previous;
            span.next = next;
            return extended(path[at]) ? at : next;
        });
    });
}
