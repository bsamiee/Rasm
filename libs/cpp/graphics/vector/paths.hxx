#pragma once

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <compare>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <limits>
#include <numbers>
#include <numeric>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/limits.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/vectors.hxx"

#include "drawings.hxx"
#include "paths.h"

#pragma clang assume_nonnull begin

namespace graphics::vector {

// --- [TYPES] ---------------------------------------------------------------------------

// --- [ROWS]

class Rows_writer {
public:
    Rows_writer(std::span<std::byte> room [[clang::lifetimebound]], std::size_t header, std::size_t alignment = 1U)
        : room_{room}, used_{scheduling::aligned(header, alignment)}, alignment_{alignment} {
        std::ranges::fill(fits() ? room_.subspan(header, used_ - header) : std::span<std::byte>{}, std::byte{});
    }

    template <std::ranges::contiguous_range Rows>
    MEANING("Puts rows after those before them, where there is room") auto store(const Rows& rows) -> void {
        const auto bytes = std::as_bytes(std::span{rows});
        const auto place = reserve(bytes.size());
        std::ranges::copy(bytes.first(place.size()), place.begin());
    }

    auto reserve(std::size_t bytes) [[clang::lifetimebound]] -> std::span<std::byte> {
        const auto first = used_;
        const auto end = first + bytes;
        used_ = scheduling::aligned(end, alignment_);
        std::ranges::fill(fits() ? room_.subspan(end, used_ - end) : std::span<std::byte>{}, std::byte{});
        return end <= room_.size() ? room_.subspan(first, bytes) : std::span<std::byte>{};
    }

    auto fits() const -> bool { return used_ <= room_.size(); }

    auto used() const -> std::size_t { return used_; }

    auto finish(const auto& header) const -> std::size_t {
        std::ranges::copy(std::as_bytes(std::span{&header, 1UZ}).first(fits() ? sizeof(header) : 0UZ), room_.begin());
        return used_;
    }

private:
    std::span<std::byte> room_;
    std::size_t used_;
    std::size_t alignment_;
};

// --- [PLACES]

struct Box {
    static constexpr auto beyond = std::numeric_limits<double>::infinity();

    simd_double2 low{beyond, beyond};
    simd_double2 high{-beyond, -beyond};

    static auto of(packed_float4 corners) -> Box {
        const auto held = simd_float4(corners);
        return {.low = simd_double(held.xy), .high = simd_double(held.zw)};
    }

    static auto endless() -> Box {
        constexpr auto most = double{std::numeric_limits<float>::max()};
        return {.low = {-most, -most}, .high = {most, most}};
    }

    static auto around(std::span<const vector_curve> curves) -> Box;

    auto empty() const -> bool { return low.x > high.x || low.y > high.y; }

    auto holds(const Box& other) const -> bool { return low.x <= other.low.x && low.y <= other.low.y && high.x >= other.high.x && high.y >= other.high.y; }

    auto with(simd_double2 at) const -> Box { return {.low = simd_min(low, at), .high = simd_max(high, at)}; }

    auto joined(const Box& other) const -> Box { return {.low = simd_min(low, other.low), .high = simd_max(high, other.high)}; }

    auto shared(const Box& other) const -> Box {
        const Box held{.low = simd_max(low, other.low), .high = simd_min(high, other.high)};
        return held.empty() ? Box{} : held;
    }

    auto grown(double margin) const -> Box { return empty() ? Box{} : Box{.low = low - margin, .high = high + margin}; }

    MEANING("Corners as floats, rounded away from the box where they lie between two") auto corners() const -> packed_float4 {
        constexpr auto most = std::numeric_limits<float>::max();
        const auto outward = [](double edge, float way) static {
            const auto near = static_cast<float>(edge);
            return (double{near} - edge) * double{way} < 0 ? std::nextafter(near, way) : near;
        };
        const auto held = shared(endless());
        return {outward(held.low.x, -most), outward(held.low.y, -most), outward(held.high.x, most), outward(held.high.y, most)};
    }

    auto packed() const -> packed_float4 { return empty() ? packed_float4{0, 0, 0, 0} : corners(); }
};

struct Projective {
    graphics::shading::Vector3 across{.x = 1, .y = 0, .z = 0};
    graphics::shading::Vector3 down{.x = 0, .y = 1, .z = 0};
    graphics::shading::Vector3 origin{.x = 0, .y = 0, .z = 1};

    static auto of(const packed_float3x2& matrix) -> Projective;

    static auto of(const packed_float3x3& matrix) -> Projective {
        return {.across = graphics::shading::Vector3::of(matrix.c0), .down = graphics::shading::Vector3::of(matrix.c1), .origin = graphics::shading::Vector3::of(matrix.c2)};
    }

    auto operator*(const graphics::shading::Vector3& at) const -> graphics::shading::Vector3 { return across * at.x + down * at.y + origin * at.z; }

    auto operator*(const Projective& inner) const -> Projective { return {.across = *this * inner.across, .down = *this * inner.down, .origin = *this * inner.origin}; }

    auto from(simd_double2 corner) const -> Projective {
        const auto moved = [&](const graphics::shading::Vector3& column) { return column - graphics::shading::Vector3::of(corner * column.z, 0); };
        return {.across = moved(across), .down = moved(down), .origin = moved(origin)};
    }

    auto determinant() const -> double { return across.dot(down.cross(origin)); }

    MEANING("Box around the places of a box, without end where some of it lies behind the eye") auto around(const Box& box) const -> Box {
        const auto placed = [&](double x, double y) { return *this * graphics::shading::Vector3{.x = x, .y = y, .z = 1}; };
        const std::array corners{placed(box.low.x, box.low.y), placed(box.high.x, box.low.y), placed(box.low.x, box.high.y), placed(box.high.x, box.high.y)};
        const auto [nearest, farthest] = std::ranges::minmax(corners, {}, &graphics::shading::Vector3::z);
        const auto joined = [](const Box& held, const graphics::shading::Vector3& corner) static { return held.with(corner.xy() / corner.z); };
        return box.empty() ? box : nearest.z * farthest.z > 0 ? std::ranges::fold_left(corners, Box{}, joined) : Box::endless();
    }

    MEANING("Box around all that is placed in a box") auto before(const Box& placed) const -> Box {
        const std::array rows{down.cross(origin), origin.cross(across), across.cross(down)};
        const auto column = [&](auto lane) { return graphics::shading::Vector3{.x = rows[0].*lane, .y = rows[1].*lane, .z = rows[2].*lane}; };
        const Projective inverse{.across = column(&graphics::shading::Vector3::x), .down = column(&graphics::shading::Vector3::y), .origin = column(&graphics::shading::Vector3::z)};
        return inverse.around(placed);
    }

    MEANING("Whether lengths grow alike in every direction") auto even() const -> bool {
        const auto squared = simd_length_squared(across.xy());
        const auto skew = std::max(std::abs(simd_dot(across.xy(), down.xy())), std::abs(squared - simd_length_squared(down.xy())));
        return !(std::abs(across.z) > 0) && !(std::abs(down.z) > 0) && origin.z > 0 && skew <= 0x1p-20 * squared;
    }

    MEANING("Place with its depth. One behind the eye moves to the nearest place before it") auto seen(simd_double2 at) const -> graphics::shading::Vector3 {
        const graphics::shading::Vector3 depths{.x = across.z, .y = down.z, .z = origin.z};
        const auto steepness = simd_length_squared(depths.xy());
        const auto missing = 0x1p-12 * depths.length() - depths.dot(graphics::shading::Vector3::of(at, 1));
        return *this * graphics::shading::Vector3::of(missing > 0 && steepness > 0 ? at + depths.xy() * (missing / steepness) : at, 1);
    }

    auto packed() const -> packed_float3x3 { return {.c0 = across.packed(), .c1 = down.packed(), .c2 = origin.packed()}; }

    auto plane() const -> packed_float3x2 {
        const auto row = [](const graphics::shading::Vector3& held) static { return packed_float2{static_cast<float>(held.x), static_cast<float>(held.y)}; };
        return {{row(across), row(down), row(origin)}};
    }
};

// --- [PATHS]

struct Path_record {
    std::vector<vector_path> paths{};
    std::vector<vector_verb> verbs{};
    std::vector<packed_float2> points{};
    std::vector<float> weights{};
    std::vector<vector_pen_sample> samples{};

    template <std::invocable<packed_float2> Transform = std::identity>
    auto geometry(const vector_paths& source, Transform map = {}) -> void {
        verbs.append_range(data::outcomes::borrowed(source.verbs, source.verb_count));
        points.append_range(data::outcomes::borrowed(source.points, source.point_count) | std::views::transform(std::move(map)));
        weights.append_range(data::outcomes::borrowed(source.weights, source.weight_count));
    }

    auto polyline(const std::ranges::sized_range auto& line, bool closed) -> void {
        points.append_range(line);
        verbs.push_back(vector_verb_move);
        verbs.insert(verbs.end(), line.size() - 1UZ, vector_verb_line);
        verbs.append_range(std::views::repeat(vector_verb_close, closed ? 1 : 0));
    }

    auto finish(std::size_t from, std::uint32_t seed) -> void {
        const auto count = static_cast<std::uint32_t>(verbs.size() - from);
        paths.append_range(std::views::repeat(vector_path{.verb_count = count, .sample_count = 0U, .seed = seed}, count > 0U ? 1 : 0));
    }

    auto write(std::span<std::byte> room) const -> std::size_t {
        Rows_writer writer{room, sizeof(vector_paths)};
        const auto store = [&]<typename Item>(const std::vector<Item>& items, const Item* _Nullable& held, std::size_t& count) {
            const auto place = writer.used();
            writer.store(items);
            held = items.empty() || !writer.fits() ? nullptr : static_cast<const Item*>(__builtin_assume_aligned(room.subspan(place).data(), alignof(Item)));
            count = items.size();
        };
        vector_paths record{};
        store(points, record.points, record.point_count);
        store(paths, record.paths, record.path_count);
        store(weights, record.weights, record.weight_count);
        store(samples, record.samples, record.sample_count);
        store(verbs, record.verbs, record.verb_count);
        return writer.finish(record);
    }
};

struct Outline_tree {
    std::vector<field_tree_leaf> leaves{};
    float seam{};

    auto write(std::span<std::byte> room) const -> std::size_t {
        const auto count = static_cast<std::uint32_t>(leaves.size());
        const auto needed = field_outline_tree_size(count);
        std::ranges::for_each(std::views::repeat(room.data(), needed <= room.size() ? 1 : 0),
            [&](std::byte* into) { field_outline_tree_write(leaves.data(), count, seam, static_cast<field_tree*>(__builtin_assume_aligned(into, alignof(field_tree)))); });
        return needed;
    }
};

struct Quadratic {
    simd_double2 start;
    simd_double2 control;
    simd_double2 end;

    auto at(double t) const -> simd_double2 {
        const auto s = 1 - t;
        return s * s * start + 2 * s * t * control + t * t * end;
    }

    auto velocity(double t) const -> simd_double2 { return 2 * ((1 - t) * (control - start) + t * (end - control)); }

    auto part(double from, double to) const -> Quadratic {
        const auto first = start + from * (control - start);
        const auto last = control + from * (end - control);
        return {.start = at(from), .control = first + to * (last - first), .end = at(to)};
    }

    auto reversed() const -> Quadratic { return {.start = end, .control = control, .end = start}; }

    auto leaving() const -> simd_double2;
    auto arriving() const -> simd_double2;

    auto low() const -> simd_double2 { return simd_min(start, end); }

    auto high() const -> simd_double2 { return simd_max(start, end); }

    auto extended() const -> bool;

    auto monotone() const -> std::array<Quadratic, 3> {
        const auto slope = start - control;
        const auto bend = slope - (control - end);
        const auto turn = [](double rise, double curve) static {
            const auto t = rise / curve;
            return t > 0 && t < 1 ? t : 0.0;
        };
        std::array cuts{0.0, turn(slope.x, bend.x), turn(slope.y, bend.y), 1.0};
        std::ranges::sort(cuts);
        const auto piece = [&](std::size_t cut) {
            auto made = part(cuts[cut], cuts[cut + 1UZ]);
            made.control = simd_clamp(made.control, made.low(), made.high());
            return made;
        };
        return {piece(0UZ), piece(1UZ), piece(2UZ)};
    }

    auto leaf(std::uint32_t source) const -> field_tree_leaf {
        const auto place = [](simd_double2 at) static { return packed_float3{.x = static_cast<float>(at.x), .y = static_cast<float>(at.y), .z = 0}; };
        return {
            .start = place(start),
            .start_along = 0.0F,
            .control = place(control),
            .end_along = 0.0F,
            .end = place(end),
            .source = source,
            .widths = {0.0F, 0.0F},
            .shares = {0.0F, 1.0F},
            .contour = field_none
        };
    }
};

struct Cubic {
    std::array<simd_double2, 4> controls{};
    std::array<double, 4> weights{1, 1, 1, 1};

    static auto of(const vector_curve& curve) -> Cubic;
    auto leaving() const -> simd_double2;
    auto arriving() const -> simd_double2;

    auto placed(const Projective& space) const -> Cubic {
        auto made = *this;
        std::ranges::for_each(std::views::zip(made.controls, made.weights), [&](auto row) {
            auto& [control, weight] = row;
            const auto at = space.seen(control);
            control = at.xy() / at.z;
            weight *= at.z;
        });
        return made;
    }

    auto at(double t) const -> simd_double2 {
        const auto s = 1 - t;
        const std::array shares{weights[0] * s * s * s, 3 * weights[1] * s * s * t, 3 * weights[2] * s * t * t, weights[3] * t * t * t};
        return (shares[0] * controls[0] + shares[1] * controls[1] + shares[2] * controls[2] + shares[3] * controls[3]) / (shares[0] + shares[1] + shares[2] + shares[3]);
    }

    auto velocity(double t) const -> simd_double2 {
        const auto s = 1 - t;
        const auto here = at(t);
        const auto part = [&](std::size_t control) { return weights[control] * (controls[control] - here); };
        const auto depth = weights[0] * s * s * s + 3 * weights[1] * s * s * t + 3 * weights[2] * s * t * t + weights[3] * t * t * t;
        return 3 * (s * s * (part(1UZ) - part(0UZ)) + 2 * s * t * (part(2UZ) - part(1UZ)) + t * t * (part(3UZ) - part(2UZ))) / depth;
    }

    auto length(double from, double to) const -> double;

    auto length_to(double t, int divisions = 4) const -> double {
        return std::ranges::fold_left(std::views::indices(divisions), 0.0, [&](double sum, int step) { return sum + length(t * step / divisions, t * (step + 1) / divisions); });
    }

    auto flatten(std::vector<Quadratic>& pieces, double flatness, double from = 0, double to = 1) const -> void {
        constexpr std::array farthest{0.2113248654051871, 0.7886751345948129};
        const auto middle = std::midpoint(from, to);
        const auto start = at(from);
        const auto end = at(to);
        const Quadratic whole{.start = start, .control = 2 * at(middle) - 0.5 * (start + end), .end = end};
        const bool near = std::ranges::all_of(farthest, [&](double t) { return simd_distance(at(std::lerp(from, to, t)), whole.at(t)) <= flatness; });
        const auto halves = [&] {
            flatten(pieces, flatness, from, middle);
            flatten(pieces, flatness, middle, to);
        };
        near || to - from <= 0x1p-12 ? pieces.append_range(whole.monotone() | std::views::filter(&Quadratic::extended)) : halves();
    }
};

struct Outlined_paths {
    vector_paths source;
    std::vector<vector_curve> curves;
    std::vector<vector_contour> contours;
    std::vector<std::uint32_t> before;

    explicit Outlined_paths(const vector_paths& paths)
        : Outlined_paths{paths, vector_paths_outline(paths, nullptr, nullptr, nullptr)} {}

    static auto trace(const vector_paths& paths, float flatness = 0) -> std::expected<Outlined_paths, scheduling_refusal> {
        const auto needs = counted(paths);
        const auto places = data::outcomes::borrowed(static_cast<const float*>(__builtin_assume_aligned(paths.points, alignof(float))), 2U * paths.point_count);
        return scheduling::every(scheduling::within("paths.verbs", needs.curve_count, 0U, std::uint32_t{vector_curve_limit}),
            scheduling::within("flatness", flatness, 0, scheduling::greatest_finite),
            scheduling::finite("paths.points", places, 2U))
            .transform([&] { return Outlined_paths{paths, needs}; });
    }

    auto paths() const -> std::span<const vector_path> { return data::outcomes::borrowed(source.paths, source.path_count); }

    auto path(std::size_t index) const [[clang::lifetimebound]] -> std::span<const vector_contour> { return std::span{contours}.subspan(before[index], before[index + 1UZ] - before[index]); }

    auto pieces(std::span<const vector_contour> rows) const [[clang::lifetimebound]] -> std::span<const vector_curve> {
        return rows.empty() ? std::span<const vector_curve>{} : std::span{curves}.subspan(rows.front().first_curve, rows.back().first_curve + rows.back().curve_count - rows.front().first_curve);
    }

    auto pieces(const vector_contour& contour) const [[clang::lifetimebound]] -> std::span<const vector_curve> { return std::span{curves}.subspan(contour.first_curve, contour.curve_count); }

    auto closed(std::span<const vector_contour> rows, double flatness) const [[clang::lifetimebound]] {
        return rows | std::views::transform([this, flatness](const vector_contour& contour) {
            const auto own = pieces(contour);
            std::vector<Quadratic> made;
            const auto append = [&](const vector_curve& curve) { Cubic::of(curve).flatten(made, flatness); };
            std::ranges::for_each(own, append);
            const simd_float2 start(own.back().end);
            const simd_float2 end(own.front().start);
            append({.start = start, .start_control = start + (end - start) / 3.0F, .end_control = end + (start - end) / 3.0F, .end = end, .weight = 1});
            return made;
        });
    }

private:
    Outlined_paths(const vector_paths& paths, vector_outline needs);

    MEANING("Curves and contours of paths, vector_none curves where the verbs take other points and weights than given") static auto counted(const vector_paths& paths) -> vector_outline;
};

struct Measured_contour {
    struct Location {
        std::size_t curve;
        double parameter;
    };

    std::vector<Cubic> curves;
    std::vector<double> distances{0.0};
    bool closed;

    Measured_contour(const Outlined_paths& paths, const vector_contour& contour)
        : closed{contour.closed != 0U} {
        std::ranges::for_each(paths.pieces(contour), [&](const vector_curve& row) {
            const auto curve = Cubic::of(row);
            const auto end = distances.back() + curve.length_to(1.0);
            const int count = end > distances.back() ? 1 : 0;
            curves.append_range(std::views::repeat(curve, count));
            distances.append_range(std::views::repeat(end, count));
        });
    }

    auto whole() const -> double { return distances.back(); }

    auto parameter_at(double along) const -> Location {
        const auto distance = std::clamp(along, 0.0, whole());
        const auto index = std::min(static_cast<std::size_t>(std::ranges::upper_bound(distances, distance) - distances.begin() - 1), curves.size() - 1UZ);
        const auto& curve = curves[index];
        const auto part = distance - distances[index];
        const auto span = distances[index + 1UZ] - distances[index];
        const auto parameter = [&](this auto&& solve, double t, double low, double high, int left) -> double {
            const auto error = curve.length_to(t) - part;
            const auto speed = simd_length(curve.velocity(t));
            const auto next = speed > 0 ? t - error / speed : low;
            const auto first = error > 0 ? low : t;
            const auto last = error > 0 ? t : high;
            return left == 0 || std::abs(error) <= span * 0x1p-24 ? t : solve(next > first && next < last ? next : std::midpoint(first, last), first, last, left - 1);
        };
        return {.curve = index, .parameter = parameter(part / span, 0.0, 1.0, 20)};
    }

    auto append(Path_record& made, double low, double high) const -> void;

    auto point(double along) const -> simd_double2 {
        const auto [index, t] = parameter_at(along);
        return curves[index].at(t);
    }

    auto at(double along, std::uint32_t contour) const -> vector_mark;
};

// --- [DRAWS]

struct Draws {
    std::uint32_t seed;

    auto word(std::uint32_t index, auto lane) const -> std::uint32_t { return shading_mixed_word(shading_mixed_word(seed ^ shading_mixed_word(std::to_underlying(lane) + 1U)) + index); }

    auto unit(std::uint32_t index, auto lane) const -> double { return word(index, lane) * 0x1p-32; }

    auto normal(std::uint32_t index, auto lane) const -> double {
        const auto angle = 2 * std::numbers::pi * word(word(index, lane), lane) * 0x1p-32;
        return std::sqrt(-2 * std::log1p(-unit(index, lane))) * std::cos(angle);
    }

    auto drift(double place, auto lane) const -> double {
        const auto before = std::floor(place);
        const auto turn = 0.5 * std::numbers::pi * (place - before);
        const auto index = static_cast<std::uint32_t>(static_cast<std::int64_t>(before));
        return std::cos(turn) * normal(index, lane) + std::sin(turn) * normal(index + 1U, lane);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto integrated(double from, double to, std::invocable<double> auto rate) {
    constexpr std::array<std::array<double, 2>, 4> nodes{
        {{-0.8611363115940526, 0.3478548451374538}, {-0.3399810435848563, 0.6521451548625461}, {0.3399810435848563, 0.6521451548625461}, {0.8611363115940526, 0.3478548451374538}}
    };
    const auto middle = std::midpoint(from, to);
    const auto half = 0.5 * (to - from);
    const auto part = [&](const std::array<double, 2>& node) { return node[1] * std::invoke(rate, middle + half * node[0]); };
    return half * (part(nodes[0]) + part(nodes[1]) + part(nodes[2]) + part(nodes[3]));
}

inline auto wide(packed_float2 point) -> simd_double2 { return simd_double(simd_float2(point)); }

inline auto packed(simd_double2 at) -> packed_float2 { return {static_cast<float>(at.x), static_cast<float>(at.y)}; }

inline auto seed_at(packed_float2 place) -> std::uint32_t {
    const auto [across, down] = std::bit_cast<std::array<std::uint32_t, 2>>(place);
    return shading_mixed_word(shading_mixed_word(across) ^ down);
}

MEANING("Seed of a path with these curves. One that states none keeps the draws of the place it starts at") inline auto seed_of(const vector_path& path, std::span<const vector_curve> curves)
    -> std::uint32_t {
    return path.seed != 0U || curves.empty() ? path.seed : seed_at(curves.front().start);
}

inline auto met(simd_double2 one, simd_double2 other) -> bool { return std::is_eq(one.x <=> other.x) && std::is_eq(one.y <=> other.y); }

inline auto cubic(simd_float2 start, simd_float2 start_control, simd_float2 end_control, simd_float2 end, float weight = 1) -> vector_curve {
    return {.start = start, .start_control = start_control, .end_control = end_control, .end = end, .weight = weight};
}

inline auto line(simd_float2 start, simd_float2 end) -> vector_curve { return cubic(start, start + (end - start) / 3.0F, end + (start - end) / 3.0F, end); }

MEANING("Conic drawn toward a control point, a parabola at a weight of 1") inline auto conic(simd_float2 start, simd_float2 control, simd_float2 end, float weight = 1) -> vector_curve {
    const auto share = 1 / (1 + 2 * weight);
    return cubic(start, share * start + 2 * weight * share * control, share * end + 2 * weight * share * control, end, (1 + 2 * weight) / 3);
}

auto totals(const std::ranges::sized_range auto& values) -> std::vector<double> {
    std::vector<double> sums(values.size() + 1U);
    std::partial_sum(values.begin(), values.end(), std::next(sums.begin()));
    return sums;
}

MEANING("Channels each piece of a contour counts in, one bit each. All between two corners share a pair, and pieces that meet at a corner share one channel") auto channels_of(
    std::size_t count, std::predicate<std::size_t> auto turns) -> std::vector<std::uint32_t> {
    constexpr std::array pairs{0b011U, 0b110U, 0b101U};
    std::vector<std::uint32_t> passed(count + 1UZ);
    const auto indices = std::views::indices(count);
    std::transform_inclusive_scan(indices.begin(), indices.end(), std::next(passed.begin()), std::plus{}, [&](std::size_t at) { return turns(at) ? 1U : 0U; });
    const auto corners = passed.back();
    passed.pop_back();
    const auto last = corners > 0U ? (corners - 1U) % pairs.size() : 0UZ;
    const auto seam = corners < 2U ? 0b111U : pairs[last == 0UZ ? 1UZ : last];
    std::ranges::transform(passed, passed.begin(), [&](std::uint32_t turned) { return turned == 0U || turned == corners ? seam : pairs[(turned - 1U) % pairs.size()]; });
    return passed;
}

MEANING("Fills a span for each curve of the contours from the first one named, with lengths in the space the curves are placed in") auto measure(
    std::span<const vector_curve> curves, std::span<const vector_contour> contours, std::uint32_t first, const Projective& space, std::span<vector_span> spans) -> void;

inline auto unit(simd_double2 way) -> simd_double2 {
    const auto length = simd_length(way);
    return length > 0 ? way / length : simd_double2{0, 0};
}

inline auto heading_of(const Cubic& curve, double t) -> simd_double2 {
    constexpr auto step = 1e-3;
    const auto velocity = curve.velocity(t);
    return unit(simd_length(velocity) > 0 ? velocity : curve.at(std::min(t + step, 1.0)) - curve.at(std::max(t - step, 0.0)));
}

inline auto Box::around(std::span<const vector_curve> curves) -> Box {
    return std::ranges::fold_left(curves, Box{}, [](const Box& held, const vector_curve& curve) static {
        return held.with(wide(curve.start)).with(wide(curve.start_control)).with(wide(curve.end_control)).with(wide(curve.end));
    });
}

inline auto Projective::of(const packed_float3x2& matrix) -> Projective {
    return {
        .across = graphics::shading::Vector3::of(wide(matrix.rows[0]), 0),
        .down = graphics::shading::Vector3::of(wide(matrix.rows[1]), 0),
        .origin = graphics::shading::Vector3::of(wide(matrix.rows[2]), 1)
    };
}

inline auto Quadratic::leaving() const -> simd_double2 { return (met(start, control) ? end : control) - start; }

inline auto Quadratic::arriving() const -> simd_double2 { return end - (met(control, end) ? start : control); }

inline auto Quadratic::extended() const -> bool { return !met(start, end); }

inline auto Cubic::of(const vector_curve& curve) -> Cubic {
    const auto weight = double{curve.weight};
    return {.controls = {wide(curve.start), wide(curve.start_control), wide(curve.end_control), wide(curve.end)}, .weights = {1, weight, weight, 1}};
}

inline auto Cubic::leaving() const -> simd_double2 {
    const auto& [start, first, last, end] = controls;
    return (!met(first, start) ? first : !met(last, start) ? last : end) - start;
}

inline auto Cubic::arriving() const -> simd_double2 {
    const auto& [start, first, last, end] = controls;
    return end - (!met(last, end) ? last : !met(first, end) ? first : start);
}

inline auto Cubic::length(double from, double to) const -> double {
    return integrated(from, to, [this](double t) { return simd_length(velocity(t)); });
}

inline auto Measured_contour::append(Path_record& made, double low, double high) const -> void {
    const auto [first, start] = parameter_at(low);
    const auto [last, end] = parameter_at(high);
    std::ranges::for_each(std::views::iota(first, last + std::size_t{end > 0.0}), [&](std::size_t index) {
        const auto& curve = curves[index];
        const auto from = index == first ? start : 0.0;
        const auto to = index == last ? end : 1.0;
        const auto cubic = [&] {
            const auto part = (to - from) / 3.0;
            made.verbs.push_back(vector_verb_cubic);
            made.points.push_back(packed(curve.at(from) + part * curve.velocity(from)));
            made.points.push_back(packed(curve.at(to) - part * curve.velocity(to)));
        };
        const auto conic = [&] {
            const auto weight = 0.5 * (3 * curve.weights[1] - 1);
            const auto control = 0.5 * (3 * curve.weights[1] * curve.controls[1] - curve.controls[0]);
            const auto depth = [weight](double low_end, double high_end) { return (1 - low_end) * (1 - high_end) + (low_end + high_end - 2 * low_end * high_end) * weight + low_end * high_end; };
            const auto middle = depth(from, to);
            const auto homogeneous = (1 - from) * (1 - to) * curve.controls[0] + (from + to - 2 * from * to) * control + from * to * curve.controls[3];
            made.verbs.push_back(vector_verb_conic);
            made.points.push_back(packed(homogeneous / middle));
            made.weights.push_back(static_cast<float>(middle / std::sqrt(depth(from, from) * depth(to, to))));
        };
        std::is_eq(curve.weights[1] <=> 1.0) ? cubic() : conic();
        made.points.push_back(packed(curve.at(to)));
    });
}

inline auto Measured_contour::at(double along, std::uint32_t contour) const -> vector_mark {
    const auto [index, t] = parameter_at(along);
    const auto& curve = curves[index];
    return {.place = packed(curve.at(t)), .tangent = packed(heading_of(curve, t)), .distance = static_cast<float>(std::clamp(along, 0.0, whole())), .contour = contour};
}

}

#pragma clang assume_nonnull end
