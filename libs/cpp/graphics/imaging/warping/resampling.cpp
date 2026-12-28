#include "resampling.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <limits>
#include <numbers>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "graphics/imaging/camera/exposure.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "maps.h"
#include "strokes.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Range {
    float low{std::numeric_limits<float>::infinity()};
    float high{-std::numeric_limits<float>::infinity()};

    static auto around(float reach) -> Range { return {.low = -reach, .high = reach}; }

    static auto endless() -> Range { return around(std::numeric_limits<float>::infinity()); }

    auto joined(const Range& other) const -> Range { return {.low = std::min(low, other.low), .high = std::max(high, other.high)}; }

    auto met(const Range& other) const -> Range { return {.low = std::max(low, other.low), .high = std::min(high, other.high)}; }

    auto scaled(float factor) const -> Range { return factor == 0.0F ? around(0.0F) : Range{.low = std::min(low * factor, high * factor), .high = std::max(low * factor, high * factor)}; }

    auto farthest() const -> float { return std::max(-low, high); }

    auto nearest() const -> float { return std::max({low, -high, 0.0F}); }

    auto bounded() const -> bool { return std::isfinite(low) && std::isfinite(high); }

    friend auto operator+(const Range& first, const Range& second) -> Range { return {.low = first.low + second.low, .high = first.high + second.high}; }

    friend auto operator-(const Range& first, const Range& second) -> Range { return {.low = first.low - second.high, .high = first.high - second.low}; }

    friend auto operator*(const Range& first, const Range& second) -> Range { return first.scaled(second.low).joined(first.scaled(second.high)); }
};

struct Point {
    float x;
    float y;
};

struct Area {
    Range across;
    Range down;

    static auto around(float right, float below) -> Area { return {.across = Range::around(right), .down = Range::around(below)}; }

    static auto endless() -> Area { return {.across = Range::endless(), .down = Range::endless()}; }

    auto joined(const Area& other) const -> Area { return {.across = across.joined(other.across), .down = down.joined(other.down)}; }

    auto met(const Area& other) const -> Area { return {.across = across.met(other.across), .down = down.met(other.down)}; }

    auto scaled(float factor) const -> Area { return {.across = across.scaled(factor), .down = down.scaled(factor)}; }

    auto bounded() const -> bool { return across.bounded() && down.bounded(); }

    auto distances(packed_float2 center) const -> Range {
        const auto right = across - Range{.low = center.x, .high = center.x};
        const auto below = down - Range{.low = center.y, .high = center.y};
        return {.low = std::hypot(right.nearest(), below.nearest()), .high = std::hypot(right.farthest(), below.farthest())};
    }

    auto corners() const -> std::array<Point, 4> {
        return {{{.x = across.low, .y = down.low}, {.x = across.high, .y = down.low}, {.x = across.high, .y = down.high}, {.x = across.low, .y = down.high}}};
    }

    friend auto operator+(const Area& first, const Area& second) -> Area { return {.across = first.across + second.across, .down = first.down + second.down}; }

    friend auto operator-(const Area& first, const Area& second) -> Area { return {.across = first.across - second.across, .down = first.down - second.down}; }
};

struct Move {
    Area place;
    Area way;
    Range delay{.low = 0.0F, .high = 0.0F};
};

struct Reads {
    Area source;
    Area way;
    Range delay;

    auto joined(const Reads& other) const -> Reads { return {.source = source.joined(other.source), .way = way.joined(other.way), .delay = delay.joined(other.delay)}; }
};

struct Frame {
    packed_float2 extent;

    auto side() const -> float { return std::min(extent.x, extent.y); }

    auto at(packed_float2 share) const -> packed_float2 { return {share.x * extent.x, share.y * extent.y}; }
};

struct Steps {
    std::vector<std::span<const std::byte>> records;
    std::span<const std::byte> rest;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RECORDS]

#pragma clang unsafe_buffer_usage begin

template <typename Record>
auto loaded(std::span<const std::byte> bytes) -> Record {
    Record held{};
    std::memcpy(&held, bytes.data(), std::min(sizeof(Record), bytes.size()));
    return held;
}

#pragma clang unsafe_buffer_usage end

auto steps_of(std::span<const std::byte> bytes, std::size_t most) -> std::vector<std::span<const std::byte>> {
    return std::ranges::fold_left(std::views::indices(most), Steps{.records = {}, .rest = bytes}, [](Steps held, std::size_t) static {
        const auto stride = held.rest.size() > sizeof(metal_step_header) ? std::size_t{loaded<metal_step_header>(held.rest).stride} : 0UZ;
        const auto whole = stride > sizeof(metal_step_header) && stride <= held.rest.size();
        held.records.append_range(std::views::repeat(held.rest.first(whole ? stride : 0UZ).subspan(whole ? sizeof(metal_step_header) : 0UZ), whole ? 1 : 0));
        held.rest = held.rest.subspan(whole ? stride : held.rest.size());
        return held;
    }).records;
}

template <typename Row>
auto rows_of(std::span<const std::byte> record) {
    constexpr auto first = (sizeof(Warp_rows) + sizeof(metal_step_header) - 1UZ) / sizeof(metal_step_header) * sizeof(metal_step_header);
    const auto listed = record.subspan(std::min(first, record.size()));
    const auto count = std::min(std::size_t{loaded<Warp_rows>(record).count}, listed.size() / sizeof(Row));
    return std::views::indices(count) | std::views::transform([listed](std::size_t index) { return loaded<Row>(listed.subspan(index * sizeof(Row))); });
}

// --- [MOVES]

auto carried(const Area& from, const Area& way) -> Move { return {.place = from + way, .way = way}; }

auto landed(const Area& from, const Area& place) -> Move { return {.place = place, .way = place - from}; }

auto anywhere() -> Move { return {.place = Area::endless(), .way = Area::endless()}; }

auto stated(const Area& from, packed_float2 farthest, const Frame& frame) -> Move {
    const auto known = farthest.x > 0.0F || farthest.y > 0.0F;
    return known ? carried(from, Area::around(frame.side() * farthest.x, frame.side() * farthest.y)) : anywhere();
}

auto projected(const Area& from, const metal_packed_float4x4& matrix) -> Move {
    struct Seen {
        Point at;
        Point way;
        float delay;
        float depth;
    };

    const auto corner = [&](const Point& at) {
        const auto& [across, down, forward, origin] = matrix.rows;
        const auto along = [&](float right, float below, float begun) { return (at.x * right) + (at.y * below) + begun; };
        const auto depth = along(across.w, down.w, origin.w);
        const Point seen{.x = along(across.x, down.x, origin.x) / depth, .y = along(across.y, down.y, origin.y) / depth};
        return Seen{.at = seen, .way = {.x = seen.x - at.x, .y = seen.y - at.y}, .delay = along(across.z, down.z, origin.z), .depth = depth};
    };
    const auto corners = from.corners() | std::views::transform(corner) | std::ranges::to<std::vector>();
    const auto spanned = [&](auto member) {
        return std::ranges::fold_left(corners, Area{}, [&](const Area& held, const Seen& seen) {
            const auto point = seen.*member;
            return held.joined({.across = {.low = point.x, .high = point.x}, .down = {.low = point.y, .high = point.y}});
        });
    };
    const auto [nearest, farthest] = std::ranges::minmax(corners | std::views::transform(&Seen::depth));
    const auto [least, most] = std::ranges::minmax(corners | std::views::transform(&Seen::delay));
    const auto place = spanned(&Seen::at);
    const auto root = std::sqrt(farthest / nearest);
    const auto leaning = (root - 1.0F) / (root + 1.0F);
    const auto way = spanned(&Seen::way) + Area::around(leaning * (place.across.high - place.across.low), leaning * (place.down.high - place.down.low));
    const Range delay{.low = least, .high = most};
    return nearest > 0.0F ? Move{.place = place, .way = way, .delay = delay} : Move{.place = Area::endless(), .way = Area::endless(), .delay = delay};
}

auto pictured(const Area& from, const Warp_picture& picture, const Frame& frame) -> Move {
    auto move = stated(from, picture.farthest, frame);
    const auto& [right, below, back, begun] = picture.gain.rows;
    const auto lags = right.z != 0.0F || below.z != 0.0F || back.z != 0.0F || begun.z != 0.0F;
    move.delay = lags ? Range::endless() : Range{.low = 0.0F, .high = 0.0F};
    return move;
}

auto turned(const Area& from, const Warp_polar& polar, const Frame& frame) -> Move {
    constexpr auto greatest_swell = 0.2105F;
    const auto side = frame.side();
    const auto center = frame.at(polar.center);
    const auto middle = Area{.across = {.low = center.x, .high = center.x}, .down = {.low = center.y, .high = center.y}};
    const auto zoomed = middle + (from - middle).scaled(std::exp2(-polar.zoom));
    const auto strip = polar.unrolling == warp_unrolling_strip;
    const auto reach = strip ? Range{.low = 0.0F, .high = std::max(from.down.farthest() / (2.0F * frame.extent.y), 0.0F) * std::exp2(-polar.zoom)}
                             : Range{.low = zoomed.distances(center).low / side, .high = zoomed.distances(center).high / side};
    const auto outer = polar.radius > 0.0F ? polar.radius : 0.5F;
    const auto winds = polar.power != 0.0F || polar.spiral != 0.0F || polar.repeat > 0.0F;
    const auto grown = outer * std::exp(((1.0F + polar.power) * std::log(std::max(reach.high, std::numeric_limits<float>::min()) / outer)) + (std::abs(polar.spiral) * std::numbers::pi_v<float>));
    const auto wound = !winds ? reach.high : polar.repeat > 0.0F ? outer : 1.0F + polar.power > 0.0F ? grown : std::numeric_limits<float>::infinity();
    const auto disc = middle + Area::around(side * wound, side * wound);
    const auto whole = strip || winds || polar.mirrors > 0U;
    const auto settled = whole ? disc : zoomed;
    const auto inside = settled.distances(center).low < side * polar.radius;
    const auto fallen = polar.falloff > 0.0F && !whole ? 1.0F - std::pow(std::min(reach.low / outer, 1.0F), 1.0F / polar.falloff) : 1.0F;
    const auto twisted = std::min(std::abs(polar.turn) * fallen * fallen * (3.0F - (2.0F * fallen)), 2.0F) * std::min(whole ? wound : reach.high, polar.radius);
    const auto moved = inside ? side * (twisted + (greatest_swell * std::abs(polar.swell) * polar.radius)) : 0.0F;
    const auto place = settled + Area::around(moved, moved);
    const auto farthest = place.distances(center).high / side;
    const auto rolled = Area{.across = {.low = 0.0F, .high = frame.extent.x}, .down = {.low = 0.0F, .high = 2.0F * farthest * frame.extent.y}};
    const auto still = !whole && polar.zoom == 0.0F;
    return polar.unrolling == warp_unrolling_disc ? landed(from, rolled) : still ? carried(from, Area::around(moved, moved)) : landed(from, place);
}

auto waved(const Area& from, const Warp_waves& waves, const Frame& frame) -> Move {
    const auto side = frame.side();
    const auto distance = from.distances(frame.at(waves.center)).low / side;
    const auto rings = waves.radius > 0.0F;
    const auto fade = std::exp(-distance * waves.decay) * (rings ? std::max(1.0F - (distance / waves.radius), 0.0F) : 1.0F);
    const auto height = side * fade * std::max(std::abs(waves.amplitude.x), std::abs(waves.amplitude.y));
    return carried(from, waves.count > 0U ? Area::around(height * std::abs(waves.amount.x), height * std::abs(waves.amount.y)) : Area::around(0.0F, 0.0F));
}

auto rolled(const Area& from, const Warp_edges& edges, const Frame& frame) -> Move {
    const auto level = [&](float down) {
        const auto share = std::clamp(down / std::max(edges.band, std::numeric_limits<float>::epsilon()), 0.0F, 1.0F);
        return 1.0F - (share * share * (3.0F - (2.0F * share)));
    };
    const auto down = from.down.scaled(1.0F / frame.extent.y);
    const Range top{.low = level(down.high), .high = level(down.low)};
    const Range bottom{.low = level(1.0F - down.low), .high = level(1.0F - down.high)};
    const auto across = (from.across - Range{.low = 0.5F * frame.extent.x, .high = 0.5F * frame.extent.x}) * (top + bottom).scaled(edges.pinch);
    return carried(from, {.across = across, .down = (top - bottom).scaled(frame.side() * edges.curl)});
}

template <typename Row, typename Reach>
auto summed(const Area& from, std::span<const std::byte> record, const Frame& frame, Reach reach) -> Move {
    const auto total = std::ranges::fold_left(rows_of<Row>(record), 0.0F, [&](float held, const Row& row) {
        const auto distances = from.distances(frame.at(row.center));
        return held + reach(row, Range{.low = distances.low / frame.side(), .high = distances.high / frame.side()});
    });
    return carried(from, Area::around(frame.side() * total, frame.side() * total));
}

auto rippled(const Warp_ripple& ripple, const Range& distance) -> float {
    const auto front = ripple.speed * ripple.age;
    return front > distance.low ? std::abs(ripple.amplitude) * std::exp(-ripple.decay * std::max(front - distance.high, 0.0F)) : 0.0F;
}

auto pulled(const Warp_pole& pole, const Range& distance) -> float {
    return pole.core > 0.0F ? std::hypot(pole.strength, pole.circulation) * std::pow(pole.core / std::max(distance.low, pole.core), pole.exponent) : 0.0F;
}

auto brushed(const Area& from, std::span<const std::byte> record, const Frame& frame) -> Move {
    const auto strokes = rows_of<Warp_stroke>(record) | std::ranges::to<std::vector>();
    const Warp_brushing brushing{
        .work = {.width = static_cast<std::uint32_t>(frame.extent.x), .height = static_cast<std::uint32_t>(frame.extent.y), .count = static_cast<std::uint32_t>(strokes.size()), .kept = 0.0F},
        .strokes = strokes.data()
    };
    const auto farthest = imaging_warp_strokes_farthest(&brushing, {.low = {from.across.low, from.down.low}, .high = {from.across.high, from.down.high}});
    return carried(from, Area::around(frame.side() * farthest.x, frame.side() * farthest.y));
}

auto faced(const Area& from, std::span<const std::byte> record) -> Move {
    const auto faces = rows_of<Warp_face>(record) | std::views::transform([&](const Warp_face& face) {
        const auto onto = projected(from, face.onto).place;
        return onto.bounded() ? projected(onto, face.shown).place : Area::endless();
    });
    return landed(from, std::ranges::fold_left(faces, Area{}, [](const Area& held, const Area& next) static { return held.joined(next); }));
}

auto turned(packed_float4 turn, packed_float3 held) -> packed_float3 {
    const packed_float3 twice{2.0F * ((turn.y * held.z) - (turn.z * held.y)), 2.0F * ((turn.z * held.x) - (turn.x * held.z)), 2.0F * ((turn.x * held.y) - (turn.y * held.x))};
    return {
        held.x + (turn.w * twice.x) + (turn.y * twice.z) - (turn.z * twice.y),
        held.y + (turn.w * twice.y) + (turn.z * twice.x) - (turn.x * twice.z),
        held.z + (turn.w * twice.z) + (turn.x * twice.y) - (turn.y * twice.x)
    };
}

auto seen_through(const Area& from, const Warp_lens& lens, const Frame& frame) -> Move {
    constexpr auto sites = 5UZ;
    const auto placed = [&](std::size_t index) -> packed_float2 {
        const auto at = [&](const Range& range, std::size_t step) { return range.low + ((range.high - range.low) * static_cast<float>(step) / static_cast<float>(sites - 1UZ)); };
        const packed_float2 pixel{
            at(from.across, index % sites) * static_cast<float>(lens.output.width) / frame.extent.x, at(from.down, index / sites) * static_cast<float>(lens.output.height) / frame.extent.y
        };
        const auto point = shading_camera_image_point(lens.input, turned(lens.turn, shading_camera_direction(lens.output, pixel)));
        return {point.x * frame.extent.x / static_cast<float>(lens.input.width), point.y * frame.extent.y / static_cast<float>(lens.input.height)};
    };
    const auto points = std::views::indices(sites * sites) | std::views::transform(placed) | std::ranges::to<std::vector>();
    const auto seen = [](packed_float2 point) static { return std::isfinite(point.x) && std::isfinite(point.y); };
    const auto place = std::ranges::fold_left(points | std::views::filter(seen), Area{}, [](const Area& held, packed_float2 point) static {
        return held.joined({.across = {.low = point.x, .high = point.x}, .down = {.low = point.y, .high = point.y}});
    });
    const auto step = [&](std::size_t apart) {
        return std::ranges::fold_left(std::views::indices(points.size() - apart), packed_float2{0.0F, 0.0F}, [&](packed_float2 held, std::size_t index) {
            const auto next = points[index + apart];
            const auto beside = (apart != 1UZ || index % sites + 1UZ < sites) && seen(points[index]) && seen(next);
            return beside ? packed_float2{std::max(held.x, std::abs(next.x - points[index].x)), std::max(held.y, std::abs(next.y - points[index].y))} : held;
        });
    };
    const auto across = step(1UZ);
    const auto down = step(sites);
    const auto whole = std::ranges::all_of(points, seen);
    const auto margin = whole ? 0.25F : 1.0F;
    return landed(from, place + Area::around(margin * (across.x + down.x), margin * (across.y + down.y)));
}

auto moved(const Area& from, const Warp_map& map, std::span<const std::byte> record, const Frame& frame) -> Move {
    switch (map.kind) {
    case warp_map_code_homography:
        return projected(from, loaded<Warp_homography>(record).matrix);
    case warp_map_code_lens:
        return seen_through(from, loaded<Warp_lens>(record), frame);
    case warp_map_code_picture:
        return pictured(from, loaded<Warp_picture>(record), frame);
    case warp_map_code_motion:
        return stated(from, loaded<Warp_motion>(record).farthest, frame);
    case warp_map_code_polar:
        return turned(from, loaded<Warp_polar>(record), frame);
    case warp_map_code_waves:
        return waved(from, loaded<Warp_waves>(record), frame);
    case warp_map_code_turbulence: {
        const auto amount = loaded<Warp_turbulence>(record).amount;
        return carried(from, Area::around(frame.side() * std::abs(amount.x), frame.side() * std::abs(amount.y)));
    }
    case warp_map_code_edges:
        return rolled(from, loaded<Warp_edges>(record), frame);
    case warp_map_code_ripples:
        return summed<Warp_ripple>(from, record, frame, rippled);
    case warp_map_code_poles:
        return summed<Warp_pole>(from, record, frame, pulled);
    case warp_map_code_strokes:
        return brushed(from, record, frame);
    case warp_map_code_faces:
        return faced(from, record);
    }
    std::unreachable();
}

// --- [CHAINS]

static_assert(warp_edge_black == metal_wrap_mode_code_black + 1U && warp_edge_clamp == metal_wrap_mode_code_clamp + 1U && warp_edge_periodic == metal_wrap_mode_code_periodic + 1U
              && warp_edge_mirror == metal_wrap_mode_code_mirror + 1U);

auto edged(const Range& place, std::uint32_t edge, float size) -> Range {
    const Range whole{.low = 0.0F, .high = size};
    const auto inside = place.low >= 0.0F && place.high <= size;
    const auto turned_back = [&] {
        const auto start = place.low - (2.0F * size * std::floor(place.low / (2.0F * size)));
        const Range held{.low = start, .high = start + (place.high - place.low)};
        const Range mirrored{.low = std::max(std::min(held.low, (2.0F * size) - held.high), 0.0F), .high = size};
        return held.high <= size                              ? held
               : held.low >= size && held.high <= 2.0F * size ? Range{.low = (2.0F * size) - held.high, .high = (2.0F * size) - held.low}
               : held.high <= 2.0F * size                     ? mirrored
                                                              : whole;
    };
    switch (static_cast<warp_edge>(edge)) {
    case warp_edge_open:
        return place;
    case warp_edge_black:
        return place.met({.low = -0.5F, .high = size + 0.5F});
    case warp_edge_clamp:
        return {.low = std::clamp(place.low, 0.0F, size), .high = std::clamp(place.high, 0.0F, size)};
    case warp_edge_periodic:
        return inside ? place : whole;
    case warp_edge_mirror:
        return inside ? place : place.bounded() ? turned_back() : whole;
    }
    std::unreachable();
}

auto chained(const Area& cell, std::span<const std::byte> chain, const Frame& frame) -> Move {
    const Move still{.place = cell, .way = Area::around(0.0F, 0.0F)};
    const Move lost{.place = Area::endless(), .way = Area::endless(), .delay = Range::endless()};
    return std::ranges::fold_left(steps_of(chain, warp_most_maps), still, [&](const Move& held, std::span<const std::byte> record) {
        const auto map = loaded<Warp_map>(record);
        const auto next = held.place.bounded() ? moved(held.place, map, record, frame) : lost;
        const auto way = next.way.scaled(map.share);
        const auto partly = map.share >= 0.0F && map.share <= 1.0F;
        const auto mixed = held.place.scaled(1.0F - map.share) + next.place.scaled(map.share);
        const auto reached = map.share == 0.0F ? held.place : partly ? mixed.met(held.place + way) : held.place + way;
        const Area kept{.across = edged(reached.across, map.across, frame.extent.x), .down = edged(reached.down, map.down, frame.extent.y)};
        const auto along = [&](const Range& before, const Range& after, const Range& step, std::uint32_t edge) { return edge == warp_edge_open || edge == warp_edge_black ? step : after - before; };
        const Area step{.across = along(held.place.across, kept.across, way.across, map.across), .down = along(held.place.down, kept.down, way.down, map.down)};
        return Move{.place = kept, .way = (held.way + step).met(kept - cell), .delay = held.delay + next.delay.scaled(map.share)};
    });
}

auto parted(const Move& move, const Warp_sampling& sampling, const Frame& frame) -> Area {
    const auto axis = frame.at(sampling.axis);
    const auto away = 2.0F * move.place.distances(axis).high / frame.side();
    const auto share = sampling.fringe != 0.0F ? std::abs(sampling.share * sampling.fringe) * std::pow(away, sampling.fringe_power) : 0.0F;
    const auto right = (std::abs(sampling.dispersion) * move.way.across.farthest()) + (share * (move.place.across - Range{.low = axis.x, .high = axis.x}).farthest());
    const auto below = (std::abs(sampling.dispersion) * move.way.down.farthest()) + (share * (move.place.down - Range{.low = axis.y, .high = axis.y}).farthest());
    return Area::around(right, below);
}

auto filtered(const Warp_sampling& sampling) -> float {
    return sampling.sampling == metal_sampling_code_lanczos ? static_cast<float>(std::clamp(sampling.reach, 1, std::int32_t{metal_sampling_limit_reach}))
                                                            : static_cast<float>(std::to_underlying(sampling.sampling));
}

auto reads_of(const Area& cell, std::span<const std::byte> chain, const Warp_sampling& sampling, const Frame& frame) -> Reads {
    const auto whole = chained(cell, chain, frame);
    const auto way = whole.way.scaled(sampling.share);
    const Move shared{.place = sampling.share == 1.0F ? whole.place : cell + way, .way = way, .delay = whole.delay.scaled(sampling.share)};
    const auto around = parted(shared, sampling, frame) + Area::around(filtered(sampling), filtered(sampling));
    const auto place = shared.place + around;
    return {
        .source = {.across = edged(place.across, std::to_underlying(sampling.across) + 1U, frame.extent.x), .down = edged(place.down, std::to_underlying(sampling.down) + 1U, frame.extent.y)},
        .way = shared.way + around,
        .delay = shared.delay
    };
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_warp_reach(const Warp_sampling* sampling, const void* moments, std::size_t bytes, packed_float2 extent, Warp_box part) noexcept -> Warp_reach {
    constexpr auto cuts = 8UZ;
#pragma clang unsafe_buffer_usage begin
    const std::span stored{static_cast<const std::byte*>(moments), bytes};
#pragma clang unsafe_buffer_usage end
    const Frame frame{.extent = extent};
    const auto chains = steps_of(stored, warp_most_moments);
    const auto cut = [](float low, float high, std::size_t index) static {
        const auto width = (high - low) / static_cast<float>(cuts);
        return Range{.low = low + (static_cast<float>(index) * width), .high = low + (static_cast<float>(index + 1UZ) * width)};
    };
    const auto found = std::ranges::fold_left(std::views::indices(cuts * cuts * chains.size()), Reads{}, [&](const Reads& held, std::size_t index) {
        const auto place = index / chains.size();
        const Area cell{.across = cut(part.low.x, part.high.x, place % cuts), .down = cut(part.low.y, part.high.y, place / cuts)};
        return held.joined(reads_of(cell, chains[index % chains.size()], *sampling, frame));
    });
    const auto lasting = found.delay.met({.low = 0.0F, .high = static_cast<float>(std::max(sampling->frames, 1U) - 1U)});
    return {
        .source = {.low = {found.source.across.low, found.source.down.low}, .high = {found.source.across.high, found.source.down.high}},
        .farthest = {std::clamp(found.way.across.farthest(), 0.0F, extent.x), std::clamp(found.way.down.farthest(), 0.0F, extent.y)},
        .delay = {lasting.low, lasting.high}
    };
}
