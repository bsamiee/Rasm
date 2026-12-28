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

#include "data/outcomes/borrowed.hpp"
#include "graphics/imaging/camera/exposure.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "maps.h"
#include "strokes.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto endless = std::numeric_limits<float>::infinity();
constexpr auto cuts = 8UZ;

// --- [TYPES] ---------------------------------------------------------------------------

struct Range {
    float low;
    float high;
};

struct Box {
    simd_float2 low;
    simd_float2 high;

    static auto around(float right, float below) -> Box { return {.low = simd_make_float2(-right, -below), .high = simd_make_float2(right, below)}; }

    static auto of(const Range& across, const Range& down) -> Box { return {.low = simd_make_float2(across.low, down.low), .high = simd_make_float2(across.high, down.high)}; }

    static auto point(simd_float2 at) -> Box { return {.low = at, .high = at}; }

    static auto nothing() -> Box { return around(-endless, -endless); }

    auto is_nothing() const -> bool { return low.x > high.x || low.y > high.y; }

    auto is_bounded() const -> bool { return std::isfinite(low.x) && std::isfinite(low.y) && std::isfinite(high.x) && std::isfinite(high.y); }

    auto along(std::size_t axis) const -> Range { return {.low = low[axis], .high = high[axis]}; }

    auto joined(const Box& other) const -> Box { return {.low = simd_min(low, other.low), .high = simd_max(high, other.high)}; }

    auto met(const Box& other) const -> Box { return {.low = simd_max(low, other.low), .high = simd_min(high, other.high)}; }

    auto scaled(float factor) const -> Box {
        return factor > 0.0F ? Box{.low = factor * low, .high = factor * high} : factor < 0.0F ? Box{.low = factor * high, .high = factor * low} : around(0.0F, 0.0F);
    }

    auto farthest() const -> simd_float2 { return simd_max(-low, high); }

    auto distances(simd_float2 center) const -> Range {
        const auto offset = *this - point(center);
        const auto nearest = simd_max(simd_max(offset.low, -offset.high), simd_make_float2(0.0F, 0.0F));
        return {.low = std::hypot(nearest.x, nearest.y), .high = std::hypot(offset.farthest().x, offset.farthest().y)};
    }

    friend auto operator+(const Box& first, const Box& second) -> Box { return {.low = first.low + second.low, .high = first.high + second.high}; }

    friend auto operator-(const Box& first, const Box& second) -> Box { return {.low = first.low - second.high, .high = first.high - second.low}; }
};

struct Move {
    Box place;
    Box way;
    Box delay{Box::around(0.0F, 0.0F)};

    static auto nothing() -> Move { return {.place = Box::nothing(), .way = Box::nothing(), .delay = Box::nothing()}; }

    auto joined(const Move& other) const -> Move { return {.place = place.joined(other.place), .way = way.joined(other.way), .delay = delay.joined(other.delay)}; }
};

struct Frame {
    simd_float2 extent;

    auto side() const -> float { return std::min(extent.x, extent.y); }

    auto at(packed_float2 share) const -> simd_float2 { return simd_make_float2(share.x, share.y) * extent; }

    auto distances(const Box& from, packed_float2 center) const -> Range {
        const auto [low, high] = from.distances(at(center));
        return {.low = low / side(), .high = high / side()};
    }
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
auto rows_of(std::span<const std::byte> record) -> std::vector<Row> {
    constexpr auto first = (sizeof(Warp_rows) + sizeof(metal_step_header) - 1UZ) / sizeof(metal_step_header) * sizeof(metal_step_header);
    const auto listed = record.subspan(std::min(first, record.size()));
    const auto count = std::min(std::size_t{loaded<Warp_rows>(record).count}, listed.size() / sizeof(Row));
    return std::views::indices(count) | std::views::transform([listed](std::size_t index) { return loaded<Row>(listed.subspan(index * sizeof(Row))); }) | std::ranges::to<std::vector>();
}

auto cell_of(const Box& part, std::size_t index) -> Box {
    const auto size = (part.high - part.low) / static_cast<float>(cuts);
    const auto low = part.low + size * simd_make_float2(static_cast<float>(index % cuts), static_cast<float>(index / cuts));
    return {.low = low, .high = low + size};
}

// --- [MOVES]

auto carried(const Box& from, const Box& way) -> Move { return {.place = from + way, .way = way}; }

auto landed(const Box& from, const Box& place) -> Move { return {.place = place, .way = place - from}; }

auto stated(const Box& from, packed_float2 farthest, const Frame& frame) -> Move {
    const auto known = farthest.x > 0.0F || farthest.y > 0.0F;
    return carried(from, known ? Box::around(farthest.x, farthest.y).scaled(frame.side()) : Box::around(endless, endless));
}

auto projected(const Box& from, const metal_packed_float4x4& matrix) -> Move {
    struct Seen {
        simd_float2 place;
        simd_float2 way;
        simd_float2 delay;
        float depth;
    };

    const auto corner = [&](std::size_t index) {
        const auto at = simd_make_float2(index % 2UZ == 0UZ ? from.low.x : from.high.x, index / 2UZ == 0UZ ? from.low.y : from.high.y);
        const auto along = [&](std::size_t lane) { return (at.x * matrix.rows[0][lane]) + (at.y * matrix.rows[1][lane]) + matrix.rows[3][lane]; };
        const auto place = simd_make_float2(along(0UZ), along(1UZ)) / along(3UZ);
        return Seen{.place = place, .way = place - at, .delay = simd_make_float2(along(2UZ), along(2UZ)), .depth = along(3UZ)};
    };
    const std::array corners{corner(0UZ), corner(1UZ), corner(2UZ), corner(3UZ)};
    const auto spanned = [&](auto member) { return std::ranges::fold_left(corners, Box::nothing(), [&](const Box& held, const Seen& seen) { return held.joined(Box::point(seen.*member)); }); };
    const auto [nearest, farthest] = std::ranges::minmax(corners | std::views::transform(&Seen::depth));
    const auto place = spanned(&Seen::place);
    const auto root = std::sqrt(farthest / nearest);
    const auto leaning = (root - 1.0F) / (root + 1.0F) * (place.high - place.low);
    const Move seen{.place = place, .way = spanned(&Seen::way) + Box::around(leaning.x, leaning.y), .delay = spanned(&Seen::delay)};
    const auto beyond = farthest > 0.0F ? Box::around(endless, endless) : Box::nothing();
    return nearest > 0.0F ? seen : Move{.place = beyond, .way = beyond, .delay = seen.delay};
}

auto pictured(const Box& from, const Warp_picture& picture, const Frame& frame) -> Move {
    auto move = stated(from, picture.farthest, frame);
    const auto lags = std::ranges::any_of(picture.gain.rows, [](packed_float4 row) static { return row.z != 0.0F; });
    move.delay = lags ? Box::around(endless, endless) : move.delay;
    return move;
}

auto turned(const Box& from, const Warp_polar& polar, const Frame& frame) -> Move {
    constexpr auto greatest_swell = 0.2105F;
    const auto side = frame.side();
    const auto center = Box::point(frame.at(polar.center));
    const auto zoomed = center + (from - center).scaled(std::exp2(-polar.zoom));
    const auto strip = polar.unrolling == warp_unrolling_strip;
    const auto reach = strip ? Range{.low = 0.0F, .high = std::max(from.farthest().y / (2.0F * frame.extent.y), 0.0F) * std::exp2(-polar.zoom)} : frame.distances(zoomed, polar.center);
    const auto outer = polar.radius > 0.0F ? polar.radius : 0.5F;
    const auto winds = polar.power != 0.0F || polar.spiral != 0.0F || polar.repeat > 0.0F;
    const auto grown = outer * std::exp(((1.0F + polar.power) * std::log(std::max(reach.high, std::numeric_limits<float>::min()) / outer)) + (std::abs(polar.spiral) * std::numbers::pi_v<float>));
    const auto wound = !winds ? reach.high : polar.repeat > 0.0F ? outer : 1.0F + polar.power > 0.0F ? grown : endless;
    const auto whole = strip || winds || polar.mirrors > 0U;
    const auto settled = whole ? center + Box::around(side * wound, side * wound) : zoomed;
    const auto unheld = simd_abs(simd_make_float2(1.0F - polar.held.x, 1.0F - polar.held.y)) / side;
    const auto offset = settled - center;
    const auto along = Box{.low = offset.low * unheld, .high = offset.high * unheld}.distances(simd_make_float2(0.0F, 0.0F));
    const auto fallen = polar.falloff > 0.0F && !whole ? 1.0F - std::pow(std::min(along.low / outer, 1.0F), 1.0F / polar.falloff) : 1.0F;
    const auto twisted = std::min(std::abs(polar.turn) * fallen * fallen * (3.0F - (2.0F * fallen)), 2.0F) * std::min(whole ? wound : along.high, polar.radius);
    const auto moved = along.low < polar.radius ? side * (twisted + (greatest_swell * std::abs(polar.swell) * polar.radius)) : 0.0F;
    const auto place = settled + Box::around(moved, moved);
    const auto rolled = Box::of({.low = 0.0F, .high = frame.extent.x}, {.low = 0.0F, .high = 2.0F * frame.distances(place, polar.center).high * frame.extent.y});
    const auto still = !whole && polar.zoom == 0.0F;
    return polar.unrolling == warp_unrolling_disc ? landed(from, rolled) : still ? carried(from, Box::around(moved, moved)) : landed(from, place);
}

auto waved(const Box& from, const Warp_waves& waves, const Frame& frame) -> Move {
    const auto distance = frame.distances(from, waves.center).low;
    const auto fade = std::exp(-distance * waves.decay) * (waves.radius > 0.0F ? std::max(1.0F - (distance / waves.radius), 0.0F) : 1.0F);
    const auto height = waves.count > 0U ? frame.side() * fade * std::max(std::abs(waves.amplitude.x), std::abs(waves.amplitude.y)) : 0.0F;
    return carried(from, Box::around(height * std::abs(waves.amount.x), height * std::abs(waves.amount.y)));
}

auto rolled(const Box& from, const Warp_edges& edges, const Frame& frame) -> Move {
    const auto level = [&](float down) {
        const auto share = std::clamp(down / std::max(edges.band, std::numeric_limits<float>::epsilon()), 0.0F, 1.0F);
        return 1.0F - (share * share * (3.0F - (2.0F * share)));
    };
    const auto [top, bottom] = std::array{from.low.y / frame.extent.y, from.high.y / frame.extent.y};
    const auto rolls = Box::of({.low = level(bottom), .high = level(top)}, {.low = level(1.0F - top), .high = level(1.0F - bottom)});
    const Range pinched{.low = edges.pinch * (rolls.low.x + rolls.low.y), .high = edges.pinch * (rolls.high.x + rolls.high.y)};
    const auto offset = from - Box::point(0.5F * frame.extent);
    const auto across = offset.scaled(pinched.low).joined(offset.scaled(pinched.high)).along(0UZ);
    const auto curled = Box::of({.low = rolls.low.x - rolls.high.y, .high = rolls.high.x - rolls.low.y}, {.low = 0.0F, .high = 0.0F}).scaled(frame.side() * edges.curl).along(0UZ);
    return carried(from, Box::of(across, curled));
}

template <typename Row, typename Reach>
auto summed(const Box& from, std::span<const std::byte> record, const Frame& frame, Reach reach) -> Move {
    const auto total = frame.side() * std::ranges::fold_left(rows_of<Row>(record), 0.0F, [&](float held, const Row& row) { return held + reach(row, frame.distances(from, row.center)); });
    return carried(from, Box::around(total, total));
}

auto rippled(const Warp_ripple& ripple, const Range& distance) -> float {
    const auto front = ripple.speed * ripple.age;
    return front > distance.low ? std::abs(ripple.amplitude) * std::exp(-ripple.decay * std::max(front - distance.high, 0.0F)) : 0.0F;
}

auto pulled(const Warp_pole& pole, const Range& distance) -> float {
    return pole.core > 0.0F ? std::hypot(pole.strength, pole.circulation) * std::pow(pole.core / std::max(distance.low, pole.core), pole.exponent) : 0.0F;
}

auto brushed(const Box& from, std::span<const Warp_stroke> strokes, const Frame& frame) -> Move {
    return std::ranges::fold_left(strokes | std::views::reverse, carried(from, Box::around(0.0F, 0.0F)), [&](const Move& held, const Warp_stroke& stroke) {
        const auto brush =
            Box::point(frame.at(stroke.center)) + Box::around((0.5F * std::abs(stroke.travel.x)) + stroke.radius, (0.5F * std::abs(stroke.travel.y)) + stroke.radius).scaled(frame.side());
        const auto farthest = warp_stroke_farthest(stroke);
        const auto way = Box::around(farthest.x, farthest.y).scaled(frame.side());
        return brush.met(held.place).is_nothing() ? held : Move{.place = held.place + way, .way = held.way + way};
    });
}

auto faced(const Box& from, std::span<const std::byte> record) -> Move {
    return landed(from, std::ranges::fold_left(rows_of<Warp_face>(record), Box::nothing(), [&](const Box& held, const Warp_face& face) {
        const auto onto = projected(from, face.onto).place;
        return held.joined(onto.is_bounded() ? projected(onto, face.shown).place : onto);
    }));
}

auto seen_through(const Box& from, const Warp_lens& lens, const Frame& frame) -> Move {
    constexpr auto sites = 5UZ;
    const auto size_of = [](const shading_camera_lens& seen) static { return simd_make_float2(static_cast<float>(seen.width), static_cast<float>(seen.height)); };
    const auto turn = simd_quaternion(simd_make_float4(lens.turn.x, lens.turn.y, lens.turn.z, lens.turn.w));
    const auto shown = [&](std::size_t index) {
        const auto share = simd_make_float2(static_cast<float>(index % sites), static_cast<float>(index / sites)) / static_cast<float>(sites - 1UZ);
        const auto pixel = (from.low + (from.high - from.low) * share) * size_of(lens.output) / frame.extent;
        const auto ahead = shading_camera_direction(lens.output, {pixel.x, pixel.y});
        const auto taken = simd_act(turn, simd_make_float3(ahead.x, ahead.y, ahead.z));
        const auto point = shading_camera_image_point(lens.input, {taken.x, taken.y, taken.z});
        return simd_make_float2(point.x, point.y) * frame.extent / size_of(lens.input);
    };
    const auto points = std::views::indices(sites * sites) | std::views::transform(shown) | std::ranges::to<std::vector>();
    const auto seen = [](simd_float2 point) static { return std::isfinite(point.x) && std::isfinite(point.y); };
    const auto step = [&](std::size_t apart) {
        return std::ranges::fold_left(std::views::indices(points.size() - apart), simd_make_float2(0.0F, 0.0F), [&](simd_float2 held, std::size_t index) {
            const auto next = points[index + apart];
            const auto beside = (apart != 1UZ || index % sites + 1UZ < sites) && seen(points[index]) && seen(next);
            return beside ? simd_max(held, simd_abs(next - points[index])) : held;
        });
    };
    const auto margin = (std::ranges::all_of(points, seen) ? 0.25F : 1.0F) * (step(1UZ) + step(sites));
    const auto place = std::ranges::fold_left(points | std::views::filter(seen), Box::nothing(), [](const Box& held, simd_float2 point) static { return held.joined(Box::point(point)); });
    return landed(from, place + Box::around(margin.x, margin.y));
}

auto moved(const Box& from, const Warp_map& map, std::span<const std::byte> record, const Frame& frame) -> Move {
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
        return carried(from, Box::around(std::abs(amount.x), std::abs(amount.y)).scaled(frame.side()));
    }
    case warp_map_code_edges:
        return rolled(from, loaded<Warp_edges>(record), frame);
    case warp_map_code_ripples:
        return summed<Warp_ripple>(from, record, frame, rippled);
    case warp_map_code_poles:
        return summed<Warp_pole>(from, record, frame, pulled);
    case warp_map_code_strokes:
        return brushed(from, rows_of<Warp_stroke>(record), frame);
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
        return {.low = std::max(place.low, -0.5F), .high = std::min(place.high, size + 0.5F)};
    case warp_edge_clamp:
        return {.low = std::clamp(place.low, 0.0F, size), .high = std::clamp(place.high, 0.0F, size)};
    case warp_edge_periodic:
        return inside ? place : whole;
    case warp_edge_mirror:
        return inside ? place : std::isfinite(place.low) && std::isfinite(place.high) ? turned_back() : whole;
    }
    std::unreachable();
}

auto edged(const Box& place, std::uint32_t across, std::uint32_t down, const Frame& frame) -> Box {
    return Box::of(edged(place.along(0UZ), across, frame.extent.x), edged(place.along(1UZ), down, frame.extent.y));
}

auto chained(const Box& cell, std::span<const std::byte> chain, const Frame& frame) -> Move {
    const auto everywhere = Box::around(endless, endless);
    return std::ranges::fold_left(steps_of(chain, warp_most_maps), carried(cell, Box::around(0.0F, 0.0F)), [&](const Move& held, std::span<const std::byte> record) {
        const auto map = loaded<Warp_map>(record);
        const auto passed = [&] {
            const auto next = held.place.is_bounded() ? moved(held.place, map, record, frame) : Move{.place = everywhere, .way = everywhere, .delay = everywhere};
            const auto way = next.way.scaled(map.share);
            const auto straight = held.place + way;
            const auto mixed = held.place.scaled(1.0F - map.share) + next.place.scaled(map.share);
            const auto partly = map.share > 0.0F && map.share < 1.0F ? mixed.met(straight) : straight;
            const auto kept = edged(map.share == 1.0F ? next.place.met(straight) : partly.joined(held.place), map.across, map.down, frame);
            const auto bent = kept - held.place;
            const auto along = [&](std::uint32_t edge, std::size_t axis) { return (edge == warp_edge_open || edge == warp_edge_black ? way : bent).along(axis); };
            return Move{.place = kept, .way = (held.way + Box::of(along(map.across, 0UZ), along(map.down, 1UZ))).met(kept - cell), .delay = held.delay + next.delay.scaled(map.share)};
        };
        return held.place.is_nothing() ? held : passed();
    });
}

auto parted(const Move& move, const Warp_sampling& sampling, const Frame& frame) -> Box {
    const auto away = 2.0F * frame.distances(move.place, sampling.axis).high;
    const auto share = sampling.fringe != 0.0F ? std::abs(sampling.share * sampling.fringe) * std::pow(away, sampling.fringe_power) : 0.0F;
    const auto offset = (move.place - Box::point(frame.at(sampling.axis))).farthest();
    const auto reach = std::abs(sampling.dispersion) * move.way.farthest() + share * offset;
    return Box::around(reach.x, reach.y);
}

auto reads_of(const Box& cell, std::span<const std::byte> chain, const Warp_sampling& sampling, const Frame& frame) -> Move {
    const auto whole = chained(cell, chain, frame);
    const auto way = whole.way.scaled(sampling.share).joined(Box::around(0.0F, 0.0F));
    const Move shared{.place = sampling.share == 1.0F ? whole.place : cell + way, .way = way, .delay = whole.delay.scaled(sampling.share)};
    const auto around = parted(shared, sampling, frame) + Box::around(warp_filter_reach(sampling), warp_filter_reach(sampling));
    const auto place = edged(shared.place + around, std::to_underlying(sampling.across) + 1U, std::to_underlying(sampling.down) + 1U, frame);
    return shared.place.is_nothing() || place.is_nothing() ? Move::nothing() : Move{.place = place, .way = shared.way + around, .delay = shared.delay};
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_warp_reach(const Warp_sampling* sampling, const void* moments, std::size_t bytes, packed_float2 extent, Warp_box part) noexcept -> Warp_reach {
    const Frame frame{.extent = simd_make_float2(extent.x, extent.y)};
    const auto chains = steps_of(data::outcomes::borrowed(static_cast<const std::byte*>(moments), bytes), warp_most_moments);
    const auto drawn = Box::of({.low = part.low.x, .high = part.high.x}, {.low = part.low.y, .high = part.high.y});
    const auto found = std::ranges::fold_left(std::views::indices(cuts * cuts * chains.size()), Move::nothing(), [&](const Move& held, std::size_t index) {
        return held.joined(reads_of(cell_of(drawn, index / chains.size()), chains[index % chains.size()], *sampling, frame));
    });
    const auto farthest = simd_clamp(found.way.farthest(), simd_make_float2(0.0F, 0.0F), frame.extent);
    const auto lasting = found.delay.along(0UZ);
    return {
        .source = {.low = {found.place.low.x, found.place.low.y}, .high = {found.place.high.x, found.place.high.y}},
        .farthest = {farthest.x, farthest.y},
        .delay = {std::max(lasting.low, 0.0F), std::min(lasting.high, static_cast<float>(std::max(sampling->frames, 1U) - 1U))}
    };
}

extern "C" auto imaging_warp_strokes_farthest(const Warp_brushing* brushing) noexcept -> packed_float2 {
    const auto& work = brushing->work;
    const Frame frame{.extent = work.width > 0U ? simd_make_float2(static_cast<float>(work.width), static_cast<float>(work.height)) : simd_make_float2(1.0F, 1.0F)};
    const auto strokes = data::outcomes::borrowed(brushing->strokes, work.count);
    const auto farthest = std::ranges::fold_left(std::views::indices(cuts * cuts), simd_make_float2(0.0F, 0.0F), [&](simd_float2 held, std::size_t index) {
        return simd_max(held, brushed(cell_of({.low = simd_make_float2(0.0F, 0.0F), .high = frame.extent}, index), strokes, frame).way.farthest());
    }) / frame.side();
    return {farthest.x, farthest.y};
}
