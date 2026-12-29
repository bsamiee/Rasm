#include "scrolls.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <numbers>
#include <numeric>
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
#include "graphics/shading/vectors.hxx"
#include "outlines.h"
#include "paths.h"
#include "paths.hxx"

#pragma clang assume_nonnull begin

namespace graphics::vector {

namespace {

using data::outcomes::borrowed;
using graphics::shading::Vector3;

// --- [TYPES] ---------------------------------------------------------------------------

struct Edge {
    simd_double2 from;
    simd_double2 to;
    double radius{};
    double error{};
    double offset{};
    double curl{};
    std::size_t stem{};
    std::uint32_t rank{};
    int sense{};

    auto distance(simd_double2 at) const -> double {
        const auto way = to - from;
        const double square = simd_length_squared(way);
        const double share = square > 0.0 ? std::clamp(simd_dot(at - from, way) / square, 0.0, 1.0) : 0.0;
        return simd_length(at - from - share * way);
    }

    auto crosses(simd_double2 at) const -> bool { return (from.y > at.y) != (to.y > at.y) && at.x < from.x + (at.y - from.y) * (to.x - from.x) / (to.y - from.y); }
};

struct Gap {
    simd_double2 center;
    double radius;
};

struct Joint {
    simd_double2 start;
    simd_double2 tangent{};
    simd_double2 heading;
    double length;
    double radius;
    double offset;
    std::size_t stem;
    std::uint32_t rank;
    int sense;

    static auto normal(simd_double2 way) -> simd_double2 { return {-way.y, way.x}; }

    auto interval(const Edge& edge, double margin) const -> std::array<double, 2> {
        const auto local = [&](simd_double2 point) { return simd_make_double2(simd_dot(point - start, heading), simd_dot(point - start, normal(heading))); };
        const auto from = local(edge.from);
        const auto to = local(edge.to);
        const auto delta = to - from;
        const auto end = [&](double sign) {
            const double height = sign * margin * delta.x * std::copysign(1.0, delta.y) / simd_length(delta);
            const double t = std::clamp((height - from.y) / delta.y, 0.0, 1.0);
            const auto point = from + t * delta;
            return point.x + sign * std::sqrt(std::max(0.0, margin * margin - point.y * point.y));
        };
        const auto parallel = [&] {
            const double reach = std::sqrt(std::max(0.0, margin * margin - from.y * from.y));
            return std::array{std::min(from.x, to.x) - reach, std::max(from.x, to.x) + reach};
        };
        return margin < 0.0 || std::min(from.y, to.y) > margin || std::max(from.y, to.y) < -margin ? std::array{Box::beyond, -Box::beyond}
               : std::abs(delta.y) > 0.0                                                           ? std::array{end(-1.0), end(1.0)}
                                                                                                   : parallel();
    }

    static auto along(const Edge& edge, Gap gap, double angle, int turn, double limit) -> std::optional<Joint> {
        const auto side = edge.to - edge.from;
        const double span = simd_length(side);
        const auto tangent = side / span;
        const auto way = std::cos(angle) * tangent + std::sin(angle) * normal(tangent);
        const auto approach = gap.center - static_cast<double>(turn) * limit * normal(way) - edge.from;
        const double run = simd_dot(approach, normal(tangent)) / std::sin(angle);
        const double past = simd_dot(approach - run * way, tangent);
        return past >= 0.0 && past <= span && run > 0.0 ? std::optional{Joint{
                                                              .start = edge.from + past * tangent,
                                                              .tangent = tangent,
                                                              .heading = way,
                                                              .length = run,
                                                              .radius = limit,
                                                              .offset = edge.offset + past,
                                                              .stem = edge.stem,
                                                              .rank = edge.rank + 1U,
                                                              .sense = turn
                                                          }}
                                                        : std::nullopt;
    }
};

class Room {
public:
    Room(std::span<const Edge> boundary [[clang::lifetimebound]], std::span<const Edge> guide [[clang::lifetimebound]], const Box& box, const vector_scroll& design)
        : boundary_{boundary}, guide_{guide}, reach_{double{design.reach}}, clearance_{double{design.clearance}}, resolution_{double{design.width} + clearance_}, stems_{guide.begin(), guide.end()} {
        const auto extent = box.high - box.low;
        const double spacing = std::max(0.5 * resolution_, std::max(extent.x, extent.y) / 128.0);
        const auto across = [spacing](double span) { return static_cast<std::size_t>(std::max(1.0, std::ceil(span / spacing))); };
        columns_ = across(extent.x);
        const auto rows = across(extent.y);
        step_ = extent / simd_make_double2(static_cast<double>(columns_), static_cast<double>(rows));
        gaps_.reserve(columns_ * rows);
        std::ranges::for_each(std::views::indices(columns_ * rows), [&](std::size_t index) {
            const auto row = index / columns_;
            const auto cell = simd_make_double2(static_cast<double>(index % columns_), static_cast<double>(row));
            const auto center = box.low + (cell + 0.5) * step_;
            gaps_.push_back({.center = center, .radius = available(center)});
        });
    }

    auto stems() const [[clang::lifetimebound]] -> std::span<const Edge> { return stems_; }

    auto occupy(std::span<const Edge> added) -> void {
        stems_.append_range(added);
        std::ranges::for_each(gaps_, [&](Gap& gap) { gap.radius = std::min(gap.radius, nearest(added, gap.center) - clearance_); });
    }

    auto openings(double balance) const -> std::vector<Gap> {
        const auto peak = [&](std::size_t index) {
            const auto x = index % columns_;
            const auto y = index / columns_;
            const auto axis = [](std::size_t at, std::size_t count) static { return std::views::iota(at > 0UZ ? at - 1UZ : 0UZ, std::min(at + 2UZ, count)); };
            const auto larger = [&](std::size_t row) {
                return std::ranges::any_of(axis(x, columns_), [&](std::size_t column) { return gaps_[row * columns_ + column].radius > gaps_[index].radius; });
            };
            return gaps_[index].radius + 0.5 * simd_length(step_) > 0.0 && std::ranges::none_of(axis(y, gaps_.size() / columns_), larger);
        };
        auto found = std::views::indices(gaps_.size()) | std::views::filter(peak) | std::views::transform([&](std::size_t index) { return refined(gaps_[index]); }) | std::ranges::to<std::vector>();
        std::erase_if(found, [](const Gap& gap) static { return gap.radius <= 0.0; });
        std::ranges::stable_sort(found, std::ranges::greater{}, &Gap::radius);
        const auto full = [&] {
            std::vector<Gap> separate;
            std::ranges::for_each(found, [&](const Gap& gap) {
                const bool overlaps = std::ranges::any_of(separate, [&](const Gap& other) { return simd_distance(other.center, gap.center) <= other.radius; });
                separate.append_range(std::views::repeat(gap, overlaps ? 0 : 1));
            });
            return separate.size() > 2UZ && separate.front().radius <= balance * separate[separate.size() / 2UZ].radius;
        };
        return balance > 0.0 && full() ? std::vector<Gap>{} : std::move(found);
    }

    auto chord(simd_double2 direction) const -> std::optional<std::array<packed_float2, 2>> {
        const auto gaps = openings(0.0);
        return borrowed(gaps.begin(), gaps.end()).and_then([&](const Gap& gap) -> std::optional<std::array<packed_float2, 2>> {
            const auto axis = simd_normalize(direction);
            const auto normal = Joint::normal(axis);
            const auto crossing = [&](const Edge& edge) -> std::optional<double> {
                const auto start = edge.from - gap.center;
                const auto finish = edge.to - gap.center;
                const double from = simd_dot(start, normal);
                const double to = simd_dot(finish, normal);
                return (from > 0.0) != (to > 0.0) ? std::optional{simd_dot(from * finish - to * start, axis) / (from - to)} : std::nullopt;
            };
            auto hits = boundary_ | std::views::transform(crossing) | std::views::join;
            const auto [first, last] = std::ranges::fold_left(hits, std::pair{-Box::beyond, Box::beyond}, [](auto ends, double at) static {
                return at < 0.0 ? std::pair{std::max(ends.first, at), ends.second} : std::pair{ends.first, std::min(ends.second, at)};
            });
            return std::isfinite(last - first) ? std::optional{std::array{packed(gap.center + first * axis), packed(gap.center + last * axis)}} : std::nullopt;
        });
    }

    auto clear(const Joint& joint, double radius, double angle) const -> bool {
        const double margin = clearance_ + radius;
        const auto hit = [&](const Edge& edge) {
            const double separation = margin + edge.radius + edge.error;
            const auto [first, last] = joint.interval(edge, separation);
            const double fork = separation / std::sin(angle) * (1.0 + 0x1p-22);
            const bool parent = edge.radius > 0.0 && edge.stem == joint.stem && !met(edge.from, edge.to) && edge.offset <= joint.offset + fork
                                && edge.offset + simd_distance(edge.from, edge.to) >= joint.offset - fork;
            return first < joint.length && last > 0.0 && !(parent && last <= fork);
        };
        const auto strip = [&] {
            auto spans = guide_ | std::views::transform([&](const Edge& edge) { return joint.interval(edge, reach_ - margin - edge.error); }) | std::ranges::to<std::vector>();
            std::ranges::sort(spans);
            return std::ranges::fold_left(spans, 0.0, [](double end, const auto& span) static {
                const auto& [first, last] = span;
                return first <= end ? std::max(end, last) : end;
            }) >= joint.length;
        };
        const auto panel = [&] { return inside(joint.start) >= margin && std::ranges::none_of(boundary_, hit); };
        return std::ranges::none_of(stems_, hit) && (boundary_.empty() ? strip() : panel());
    }

private:
    std::span<const Edge> boundary_;
    std::span<const Edge> guide_;
    double reach_;
    double clearance_;
    double resolution_;
    std::vector<Edge> stems_;
    std::vector<Gap> gaps_{};
    std::size_t columns_{};
    simd_double2 step_{};

    auto refined(Gap start) const -> Gap {
        const int levels = 5 + std::ilogb(std::max(1.0, simd_length(step_) / std::max(start.radius, resolution_)));
        return std::ranges::fold_left(std::views::indices(levels), start, [&](Gap best, int level) {
            const auto stride = std::ldexp(0.5, -level) * step_;
            const auto sample = [&](int index) {
                const auto row = index / 3;
                const auto center = best.center + stride * simd_make_double2(index % 3 - 1, row - 1);
                return Gap{.center = center, .radius = available(center)};
            };
            return std::ranges::max(std::views::indices(9) | std::views::transform(sample), {}, &Gap::radius);
        });
    }

    static auto nearest(std::span<const Edge> edges, simd_double2 at, bool strip = false) -> double {
        return std::ranges::fold_left(edges, Box::beyond, [&](double held, const Edge& edge) { return std::min(held, edge.distance(at) + (strip ? edge.error : -edge.radius - edge.error)); });
    }

    auto inside(simd_double2 at) const -> double {
        const auto count = std::ranges::count_if(boundary_, [&](const Edge& edge) { return edge.crosses(at); });
        const double distance = nearest(boundary_, at);
        return boundary_.empty() ? reach_ - nearest(guide_, at, true) : count % 2 != 0 ? distance : -std::abs(distance);
    }

    auto available(simd_double2 at) const -> double { return std::min(inside(at), nearest(stems_, at)) - clearance_; }
};

struct Pen {
    simd_double2 place{};
    simd_double2 way{1.0, 0.0};

    auto operator()(simd_double2 at) const -> simd_double2 { return place + way * at.x + Joint::normal(way) * at.y; }
};

struct Scroll {
    vector_scroll design;
    std::span<const vector_paths> leaves;
    field_response widths;
    Path_record drawing{};

    auto width(std::uint32_t rank) const -> double { return double{design.width} * std::pow(double{design.taper}, static_cast<double>(rank)); }

    auto pitch(std::uint32_t rank) const -> double { return width(rank) + double{design.clearance}; }

    auto trace(const vector_paths& source, Pen pen, const Joint& joint, bool boundary = false) -> std::vector<Edge> {
        const auto drawn = outlined(source);
        const auto paths = borrowed(source.paths, source.path_count);
        const double scale = simd_length(pen.way);
        const double radius = boundary ? 0.0 : 0.5 * width(joint.rank);
        const double tolerance = pitch(joint.rank) / 32.0;
        std::vector<Edge> edges;
        const auto append = [&](std::size_t index) {
            const auto first = drawing.samples.size();
            const auto contours = std::span{drawn.contours}.subspan(drawn.before[index], drawn.before[index + 1UZ] - drawn.before[index]);
            double length{};
            const auto sample = [&](simd_double2 point, bool start) {
                const packed_float4 values{0.0F, static_cast<float>(joint.rank), static_cast<float>(joint.sense), start ? 1.0F : 0.0F};
                drawing.samples.push_back({.place = packed(point), .distance = static_cast<float>(length), .altitude = std::numbers::pi_v<float> * 0.5F, .values = values});
            };
            std::ranges::for_each(contours, [&](const vector_contour& contour) {
                const auto curves = std::span{drawn.curves}.subspan(contour.first_curve, contour.curve_count);
                const Edge stem{.radius = radius, .curl = joint.radius, .stem = drawing.samples.size(), .rank = joint.rank, .sense = joint.sense};
                const auto start = pen(wide(curves.front().start));
                sample(start, true);
                std::ranges::for_each(curves, [&](const vector_curve& curve) {
                    const auto arc = Cubic::of(curve);
                    const auto weighted = [&](std::size_t control) { return Vector3::of(pen(arc.controls[control]), 1.0) * arc.weights[control]; };
                    const auto divide = [&](this const auto& again, const std::array<Vector3, 4>& points, double from, double to, int depth) -> void {
                        const auto& [origin, outgoing, incoming, finish] = points;
                        const auto place = [](Vector3 point) static { return point.xy() / point.z; };
                        auto edge = stem;
                        edge.from = wide(drawing.samples.back().place);
                        edge.to = wide(packed(place(finish)));
                        edge.offset = length;
                        edge.error = std::ranges::max(points | std::views::transform([&](Vector3 point) { return edge.distance(place(point)); }));
                        const auto split = [&] {
                            const auto initial = (origin + outgoing) * 0.5;
                            const auto between = (outgoing + incoming) * 0.5;
                            const auto final = (incoming + finish) * 0.5;
                            const auto left = (initial + between) * 0.5;
                            const auto right = (between + final) * 0.5;
                            const auto middle = (left + right) * 0.5;
                            const double t = std::midpoint(from, to);
                            again(std::array{origin, initial, left, middle}, from, t, depth + 1);
                            again(std::array{middle, right, final, finish}, t, to, depth + 1);
                        };
                        const auto emit = [&] {
                            length += scale * arc.length(from, to);
                            sample(edge.to, false);
                            edges.append_range(std::views::repeat(edge, !met(edge.from, edge.to) || edge.error > 0.0 ? 1 : 0));
                        };
                        return depth < 12 && (edge.error > tolerance || (!boundary && widths.knots.count > 0U && depth < 4)) ? split() : emit();
                    };
                    divide(std::array{weighted(0), weighted(1), weighted(2), weighted(3)}, 0.0, 1.0, 0);
                });
                const auto end = wide(drawing.samples.back().place);
                edges.append_range(std::views::repeat(Edge{.from = end, .to = start}, boundary && !met(start, end) ? 1 : 0));
            });
            const auto samples = std::span{drawing.samples}.subspan(first);
            const auto full = static_cast<float>(length);
            const auto factor = static_cast<float>(2.0 * radius / double{design.width});
            std::ranges::for_each(samples, [&](vector_pen_sample& row) {
                const float share = full > 0.0F ? row.distance / full : 0.0F;
                const float pressure = widths.knots.count > 0U ? field_response_at(widths, packed_float4{share, share, share, share}).x : 1.0F;
                row.pressure = factor * std::clamp(pressure, 0.0F, 1.0F);
                row.values.x = 0.5F * design.width * row.pressure;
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

    auto trace(const Path_record& path, const Joint& joint) -> std::vector<Edge> {
        const vector_path row{.verb_count = static_cast<std::uint32_t>(path.verbs.size())};
        const vector_paths stroke{
            .paths = &row,
            .path_count = 1UZ,
            .verbs = path.verbs.data(),
            .verb_count = path.verbs.size(),
            .points = path.points.data(),
            .point_count = path.points.size(),
            .weights = path.weights.data(),
            .weight_count = path.weights.size()
        };
        return trace(stroke, {}, joint);
    }

    auto curl(const Joint& joint) -> std::vector<Edge> {
        constexpr double quarter = std::numbers::pi * 0.5;
        const double spacing = pitch(joint.rank);
        const double leaf_size = leaves.empty() ? 0.0 : double{design.leaf} * std::pow(double{design.shrink}, static_cast<double>(joint.rank));
        Path_record path{.verbs = {vector_verb_move}, .points = {packed(joint.start)}};
        const Pen first{.place = joint.start + joint.length * joint.heading, .way = joint.heading};
        const double handle = std::min(joint.length / 3.0, 0.5 * width(joint.rank));
        const auto feeder = std::array{packed(joint.start + handle * joint.tangent), packed(first.place - handle * joint.heading), packed(first.place)};
        path.verbs.append_range(std::views::repeat(vector_verb_cubic, joint.length > 0.0 ? 1 : 0));
        path.points.append_range(std::span{feeder}.first(joint.length > 0.0 ? feeder.size() : 0UZ));
        const double eye = std::min(std::max(0.5 * leaf_size, spacing), 0.5 * joint.radius);
        const double sweep = std::min({std::abs(double{design.turn}), 4.0 * quarter * (joint.radius - eye) / spacing, quarter * (vector_curve_limit - 1U)});
        const auto count = static_cast<std::size_t>(std::ceil(sweep / quarter));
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
            return Pen{.place = tip, .way = std::cos(angle) * pen.way + std::sin(angle) * Joint::normal(pen.way)};
        };
        const auto last = std::ranges::fold_left(std::views::indices(count), first, advance);
        auto edges = trace(path, joint);
        const auto leaf = [&](const vector_paths& shape) {
            const Pen pen{.place = last.place, .way = static_cast<double>(joint.sense) * std::min(0.5 * leaf_size, eye) * Joint::normal(last.way)};
            const auto center = pen.place + pen.way;
            const auto _ = trace(shape, pen, joint);
            edges.push_back({.from = center, .to = center, .radius = simd_length(pen.way) + 0.5 * width(joint.rank), .stem = drawing.samples.size()});
        };
        std::ranges::for_each(leaf_size > 0.0 ? leaves.subspan(joint.rank % leaves.size(), 1UZ) : leaves.first(0UZ), leaf);
        return edges;
    }

    auto joint_in(const Room& room, Gap gap) const -> std::optional<Joint> {
        const int sense = design.turn < 0.0F ? -1 : 1;
        const auto root = [&] -> std::optional<Joint> {
            const double radius = gap.radius - 0.5 * width(0U);
            return radius >= 2.0 * pitch(0U)
                       ? std::optional{Joint{.start = gap.center - simd_make_double2(0.0, static_cast<double>(sense) * radius), .heading = {1.0, 0.0}, .radius = radius, .sense = sense}}
                       : std::nullopt;
        };
        const auto branch = [&] {
            const auto preferred = [&](const Joint& joint, const Joint& best) {
                return design.order == vector_scroll_order_rank && joint.rank != best.rank  ? joint.rank < best.rank
                       : design.order == vector_scroll_order_tip && joint.stem != best.stem ? joint.stem > best.stem
                                                                                            : joint.length > best.length;
            };
            const auto eligible = [&](const Edge& edge) { return edge.rank + 1U < design.ranks && !met(edge.from, edge.to); };
            const auto choose = [&](std::optional<Joint> best, const Edge& edge) {
                const auto rank = edge.rank + 1U;
                const double radius = 0.5 * width(rank);
                const double limit = std::min(gap.radius - radius, edge.curl * double{design.shrink});
                const auto angle = double{design.angle};
                const auto turn = edge.sense == 0 ? sense : -edge.sense;
                const auto consider = [&](const std::optional<Joint>& held, double departure) {
                    const auto joint = Joint::along(edge, gap, departure, turn, limit);
                    return joint && (!held || preferred(*joint, *held)) && room.clear(*joint, radius, angle) ? joint : held;
                };
                return limit >= 2.0 * pitch(rank) && radius > 0.0 ? std::ranges::fold_left(std::array{angle, -angle}, best, consider) : best;
            };
            return std::ranges::fold_left(room.stems() | std::views::filter(eligible), std::optional<Joint>{}, choose);
        };
        return room.stems().empty() ? root() : branch();
    }

    auto grow(const vector_paths& region, const vector_paths& guide) -> Path_record {
        const auto boundary = trace(region, {}, {}, true);
        drawing = {};
        constexpr Joint trunk{.radius = std::numeric_limits<double>::max()};
        const auto stems = trace(guide, {}, trunk);
        const auto bounds = std::ranges::fold_left(boundary.empty() ? stems : boundary, Box{}, [](Box box, const Edge& edge) static { return box.with(edge.from).with(edge.to); });
        const auto box = bounds.grown(boundary.empty() ? double{design.reach} : 0.0);
        const auto filled = [&] {
            Room room{boundary, stems, box, design};
            const simd_double2 axis{double{design.axis.x}, double{design.axis.y}};
            const auto line = stems.empty() && simd_length_squared(axis) > 0.0 ? room.chord(axis) : std::nullopt;
            const auto cross = [&](const std::array<packed_float2, 2>& ends) {
                Path_record path{};
                path.polyline(ends, false);
                room.occupy(trace(path, trunk));
            };
            std::ranges::for_each(line, cross);
            const auto next = [&](std::size_t count) -> std::optional<std::size_t> {
                const auto gaps = room.openings(count > 1UZ ? double{design.balance} : 0.0);
                auto options = gaps | std::views::transform([&](Gap gap) { return joint_in(room, gap); }) | std::views::join;
                return borrowed(options.begin(), options.end()).and_then([&](const Joint& joint) -> std::optional<std::size_t> {
                    const auto edges = curl(joint);
                    room.occupy(edges);
                    return edges.empty() || design.ranks == 1U ? std::nullopt : std::optional{count + 1UZ};
                });
            };
            const bool curls = std::abs(design.turn) > 0.0F && (room.stems().empty() || design.ranks > 1U);
            const auto _ = data::outcomes::iterate(0UZ, [&](std::size_t count) { return curls ? next(count) : std::nullopt; });
            return std::move(drawing);
        };
        return box.empty() ? std::move(drawing) : filled();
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
                scheduling::within("width_count", width_count, 0UZ, std::numeric_limits<std::uint32_t>::max()),
                traceable(*region),
                traceable(*guide),
                data::outcomes::each(shapes, [](const vector_paths& leaf) static { return traceable(leaf); }))
                .transform([&] {
                    const field_response response{.knots = {.first = widths, .count = static_cast<std::uint32_t>(width_count)}, .blend = field_blend_smooth};
                    return scroll->ranks == 0U ? Path_record{} : Scroll{.design = *scroll, .leaves = shapes, .widths = response}.grow(*region, *guide);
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
            .position = {.x = point.place.x * unit, .y = point.place.y * unit, .z = 0.0F},
            .width = point.values.x * unit,
            .facing = {.x = 0.0F, .y = 0.0F, .z = 1.0F},
            .pressure = point.pressure,
            .from = point.values.w > 0.0F || index == 0UZ ? field_none : static_cast<std::uint32_t>(index - 1UZ),
            .smoothness = 1.0F
        };
    });
}

}

#pragma clang assume_nonnull end
