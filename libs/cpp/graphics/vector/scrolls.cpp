#include "scrolls.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/vectors.h"
#include "graphics/scheduling/limits.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/lowering.h"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/fields/scroll.hxx"
#include "outlines.h"
#include "paths.h"
#include "paths.hxx"

#pragma clang assume_nonnull begin

namespace graphics::vector {

namespace {

using data::outcomes::borrowed;
using graphics::shading::Scroll_edge;
using graphics::shading::Scroll_gap;
using graphics::shading::Scroll_joint;
using graphics::shading::Scroll_room;

// --- [TYPES] ---------------------------------------------------------------------------

struct Pen {
    simd_double2 place{};
    simd_double2 way{1.0, 0.0};

    auto operator()(simd_double2 at) const -> simd_double2 { return place + way * at.x + Scroll_joint::normal(way) * at.y; }
};

struct Curl {
    Path_record stroke{};
    Pen leaf{};

    auto paths() const [[clang::lifetimebound]] -> vector_paths {
        return {
            .paths = stroke.paths.data(),
            .path_count = stroke.paths.size(),
            .verbs = stroke.verbs.data(),
            .verb_count = stroke.verbs.size(),
            .points = stroke.points.data(),
            .point_count = stroke.points.size(),
            .weights = stroke.weights.data(),
            .weight_count = stroke.weights.size()
        };
    }

    static auto of(const Scroll_joint& joint, double turn, double pitch, double leaf_size) -> Curl {
        constexpr double quarter = std::numbers::pi * 0.5;
        Curl curl;
        auto& path = curl.stroke;
        path.verbs.push_back(vector_verb_move);
        path.points.push_back(packed(joint.start));
        const Pen first{.place = joint.start + joint.length * joint.heading, .way = joint.heading};
        path.verbs.append_range(std::views::repeat(vector_verb_line, joint.length > 0.0 ? 1 : 0));
        path.points.append_range(std::views::repeat(packed(first.place), joint.length > 0.0 ? 1 : 0));
        const double eye = std::clamp(0.5 * leaf_size, pitch, 0.5 * joint.radius);
        const double sweep = std::min(std::abs(turn), 4.0 * quarter * (joint.radius - eye) / pitch);
        const auto count = static_cast<std::size_t>(std::min(std::ceil(sweep / quarter), static_cast<double>(vector_curve_limit)));
        const double angle = static_cast<double>(joint.sense) * sweep / static_cast<double>(count);
        const double drop = (joint.radius - eye) / static_cast<double>(count);
        const double weight = std::cos(0.5 * angle);
        const auto advance = [&](Pen pen, std::size_t index) {
            const double radius = joint.radius - static_cast<double>(index) * drop;
            const auto tip = pen(simd_double2{radius * std::abs(std::sin(angle)), static_cast<double>(joint.sense) * radius * (1.0 - std::cos(angle))});
            path.verbs.push_back(vector_verb_conic);
            path.points.push_back(packed(pen.place + radius * std::abs(std::tan(0.5 * angle)) * pen.way));
            path.points.push_back(packed(tip));
            path.weights.push_back(static_cast<float>(weight));
            return Pen{.place = tip, .way = std::cos(angle) * pen.way + std::sin(angle) * Scroll_joint::normal(pen.way)};
        };
        const auto last = std::ranges::fold_left(std::views::indices(count), first, advance);
        path.paths.push_back({.verb_count = static_cast<std::uint32_t>(path.verbs.size())});
        curl.leaf = {.place = last.place, .way = static_cast<double>(joint.sense) * std::min(0.5 * leaf_size, eye) * Scroll_joint::normal(last.way)};
        return curl;
    }
};

struct Scroll {
    const vector_scroll& design;
    std::span<const vector_paths> leaves;
    field_response widths;
    Path_record drawing{};

    auto width(std::uint32_t rank) const -> double { return double{design.width} * std::pow(double{design.taper}, static_cast<double>(rank)); }

    auto pitch(std::uint32_t rank) const -> double { return width(rank) + double{design.clearance}; }

    static auto sample(simd_double2 point, double distance, bool start, const Scroll_joint& joint) -> vector_pen_sample {
        const float rank = static_cast<float>(joint.rank);
        return {
            .place = packed(point),
            .distance = static_cast<float>(distance),
            .pressure = 1.0F,
            .altitude = std::numbers::pi_v<float> * 0.5F,
            .values = {0.0F, rank, static_cast<float>(joint.sense), start ? 1.0F : 0.0F}
        };
    }

    auto trace(const vector_paths& source, Pen pen, const Scroll_joint& joint, bool boundary = false) -> std::vector<Scroll_edge> {
        const auto drawn = outlined(source);
        const auto paths = borrowed(source.paths, source.path_count);
        const double scale = simd_length(pen.way);
        const auto stem = drawing.paths.size();
        std::vector<Scroll_edge> edges;
        const auto append = [&](std::size_t index) {
            const auto first = drawing.samples.size();
            const auto contours = std::span{drawn.contours}.subspan(drawn.before[index], drawn.before[index + 1UZ] - drawn.before[index]);
            double length{};
            std::ranges::for_each(contours, [&](const vector_contour& contour) {
                const auto curves = std::span{drawn.curves}.subspan(contour.first_curve, contour.curve_count);
                const auto start = pen(wide(curves.front().start));
                drawing.samples.push_back(sample(start, length, true, joint));
                std::ranges::for_each(curves, [&](const vector_curve& curve) {
                    const auto arc = Cubic::of(curve);
                    const auto span = scale * arc.length(0.0, 1.0);
                    const auto chord = simd_distance(arc.controls.front(), arc.controls.back()) * scale;
                    const auto divisions = static_cast<std::size_t>(std::ceil(std::clamp(std::sqrt(std::max(0.0, (span - chord) * 24.0 / pitch(joint.rank))), 1.0, 512.0)));
                    const auto steps = widths.knots.count > 0U && !boundary ? std::max(divisions, 16UZ) : divisions;
                    std::ranges::for_each(std::views::indices(steps), [&](std::size_t step) {
                        const double t = static_cast<double>(step + 1UZ) / static_cast<double>(steps);
                        drawing.samples.push_back(sample(pen(arc.at(t)), length + scale * arc.length(0.0, t), false, joint));
                    });
                    length += span;
                });
                const auto end = wide(drawing.samples.back().place);
                edges.append_range(std::views::repeat(Scroll_edge{.from = end, .to = start}, boundary && !met(start, end) ? 1 : 0));
            });
            auto samples = std::span{drawing.samples}.subspan(first);
            const float full = static_cast<float>(length);
            const float factor = static_cast<float>(std::pow(double{design.taper}, static_cast<double>(joint.rank)));
            std::ranges::for_each(samples, [&](vector_pen_sample& row) {
                const float share = full > 0.0F ? row.distance / full : 0.0F;
                const float pressure = widths.knots.count > 0U ? field_response_at(widths, packed_float4{share, share, share, share}).x : 1.0F;
                row.pressure = factor * std::clamp(pressure, 0.0F, 1.0F);
                row.values.x = 0.5F * design.width * row.pressure;
            });
            const auto connected = [](const auto& pair) static {
                const auto& [a, b] = pair;
                return b.values.w <= 0.0F && !met(wide(a.place), wide(b.place));
            };
            std::ranges::for_each(samples | std::views::pairwise | std::views::filter(connected), [&](const auto& pair) {
                const auto& [a, b] = pair;
                edges.push_back(
                    {.from = wide(a.place),
                        .to = wide(b.place),
                        .radius = boundary ? 0.0 : 0.5 * width(joint.rank),
                        .curl = joint.radius,
                        .stem = stem + index,
                        .rank = joint.rank,
                        .sense = joint.sense});
            });
            auto row = paths[index];
            row.sample_count = static_cast<std::uint32_t>(samples.size());
            drawing.paths.push_back(row);
        };
        std::ranges::for_each(std::views::indices(paths.size()), append);
        drawing.verbs.append_range(borrowed(source.verbs, source.verb_count));
        drawing.points.append_range(borrowed(source.points, source.point_count) | std::views::transform([&](packed_float2 point) { return packed(pen(wide(point))); }));
        drawing.weights.append_range(borrowed(source.weights, source.weight_count));
        return edges;
    }

    auto preferred(const Scroll_joint& a, const Scroll_joint& b) const -> bool {
        switch (design.order) {
        case vector_scroll_order_longest:
            return a.length > b.length;
        case vector_scroll_order_rank:
            return a.rank != b.rank ? a.rank < b.rank : a.length > b.length;
        case vector_scroll_order_tip:
            return a.stem != b.stem ? a.stem > b.stem : a.length > b.length;
        }
        __builtin_unreachable();
    }

    auto joint_in(const Scroll_room& room, Scroll_gap gap) const -> std::optional<Scroll_joint> {
        const int sense = design.turn < 0.0F ? -1 : 1;
        const auto root = [&]() -> std::optional<Scroll_joint> {
            const double radius = gap.radius - 0.5 * width(0U);
            return radius >= 2.0 * pitch(0U)
                       ? std::optional{Scroll_joint{.start = gap.center - simd_make_double2(0.0, static_cast<double>(sense) * radius), .heading = {1.0, 0.0}, .radius = radius, .sense = sense}}
                       : std::nullopt;
        };
        const auto branch = [&] {
            std::optional<Scroll_joint> best;
            const auto eligible = [&](const Scroll_edge& edge) { return edge.rank + 1U < design.ranks && !met(edge.from, edge.to); };
            std::ranges::for_each(room.stems() | std::views::filter(eligible), [&](const Scroll_edge& edge) {
                const auto rank = edge.rank + 1U;
                const double radius = 0.5 * width(rank);
                const double limit = std::min(gap.radius - radius, edge.curl * double{design.shrink});
                const auto angle = double{design.angle};
                const auto turn = edge.sense == 0 ? sense : -edge.sense;
                const auto consider = [&](double departure) {
                    const auto joint = Scroll_joint::along(edge, gap, departure, turn, limit);
                    const bool clear = joint && (!best || preferred(*joint, *best)) && room.clear(*joint, radius, angle);
                    best = clear ? joint : best;
                };
                const std::array angles{angle, -angle};
                std::ranges::for_each(std::span{angles}.first(limit >= 2.0 * pitch(rank) && radius > 0.0 ? angles.size() : 0UZ), consider);
            });
            return best;
        };
        return room.stems().empty() ? root() : branch();
    }

    auto grow(const vector_paths& region, const vector_paths& guide) -> Path_record {
        const auto boundary = trace(region, {}, {}, true);
        drawing = {};
        const auto stems = trace(guide, {}, {.radius = std::numeric_limits<double>::max()});
        const auto bounds = std::ranges::fold_left(boundary.empty() ? stems : boundary, Box{}, [](Box box, const Scroll_edge& edge) static { return box.with(edge.from).with(edge.to); });
        const auto box = bounds.grown(boundary.empty() ? double{design.reach} : 0.0);
        const auto filled = [&] {
            Scroll_room room{boundary, stems, box.low, box.high, double{design.reach}, double{design.clearance}, double{design.width}};
            const auto next = [&](std::size_t count) -> std::optional<std::size_t> {
                const auto gaps = room.openings(count > 1UZ ? double{design.balance} : 0.0);
                const auto candidate = [&](Scroll_gap gap) { return joint_in(room, room.refined(gap)); };
                auto options = gaps | std::views::transform(candidate);
                const auto found = std::ranges::find_if(options, [](const auto& option) static { return option.has_value(); });
                const auto draw = [&](const Scroll_joint& joint) -> std::optional<std::size_t> {
                    const double leaf_size = leaves.empty() ? 0.0 : double{design.leaf} * std::pow(double{design.shrink}, static_cast<double>(joint.rank));
                    const auto curl = Curl::of(joint, double{design.turn}, pitch(joint.rank), leaf_size);
                    auto edges = trace(curl.paths(), {}, joint);
                    const auto leaf = [&](const vector_paths& shape) {
                        trace(shape, curl.leaf, joint);
                        const auto center = curl.leaf.place + curl.leaf.way;
                        edges.push_back({.from = center, .to = center, .radius = simd_length(curl.leaf.way) + 0.5 * width(joint.rank), .stem = drawing.paths.size()});
                    };
                    std::ranges::for_each(leaves | std::views::drop(static_cast<std::ptrdiff_t>(leaves.empty() ? 0UZ : joint.rank % leaves.size())) | std::views::take(leaf_size > 0.0 ? 1 : 0), leaf);
                    room.occupy(edges);
                    return edges.empty() ? std::nullopt : std::optional{count + 1UZ};
                };
                return found == options.end() ? std::nullopt : (*found).and_then(draw);
            };
            data::outcomes::iterate(0UZ, next);
            return std::move(drawing);
        };
        return box.empty() || design.ranks == 0U || std::abs(design.turn) <= 0.0F ? std::move(drawing) : filled();
    }
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

extern "C" auto vector_paths_scroll(const vector_scroll* scroll,
    const vector_paths* region,
    const vector_paths* guide,
    const vector_paths* _Nullable leaves,
    std::size_t leaf_count,
    const field_knot* _Nullable widths,
    std::size_t width_count,
    void* _Nullable storage,
    std::size_t size,
    scheduling_refusal* _Nullable refusal) noexcept -> std::size_t {
    return scheduling::stated(
        [&] {
            const auto shapes = borrowed(leaves, leaf_count);
            return scheduling::every(scheduling::within_limits(*scroll),
                scheduling::within("width", scroll->width, scheduling::least_normal, scheduling::greatest_finite),
                traceable(*region),
                traceable(*guide),
                data::outcomes::each(shapes, [](const vector_paths& leaf) static { return traceable(leaf); }))
                .transform([&] {
                    const field_response response{.knots = {.first = widths, .count = static_cast<std::uint32_t>(width_count)}, .blend = field_blend_smooth};
                    return Scroll{.design = *scroll, .leaves = shapes, .widths = response}.grow(*region, *guide);
                });
        },
        storage,
        size,
        refusal);
}

extern "C" auto vector_scroll_waypoints(const vector_paths* paths, float unit, field_waypoint* waypoints) noexcept -> void {
    const auto samples = borrowed(paths->samples, paths->sample_count);
    std::ranges::transform(std::views::indices(samples.size()), waypoints, [&](std::size_t index) {
        const auto& point = samples[index];
        return field_waypoint{
            .position = {point.place.x * unit, point.place.y * unit, 0.0F},
            .width = point.values.x * unit,
            .facing = {0.0F, 0.0F, 1.0F},
            .pressure = point.pressure,
            .from = point.values.w > 0.0F || index == 0UZ ? field_none : static_cast<std::uint32_t>(index - 1UZ),
            .smoothness = 1.0F
        };
    });
}

}

#pragma clang assume_nonnull end
