#include "resampling.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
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
#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/imaging/analysis/pyramids.hxx"
#include "graphics/imaging/motion.hxx"
#include "graphics/imaging/records.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/camera.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

#include "maps.h"
#include "strokes.h"

namespace graphics::imaging {

namespace {

using data::outcomes::borrowed;
using scheduling::constant;
using scheduling::every;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reach;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;
using scheduling::within_limits;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto endless = std::numeric_limits<float>::infinity();
constexpr auto cuts = 8UZ;
constexpr auto first_row = (sizeof(imaging_warp_rows) + sizeof(parameter_step) - 1UZ) / sizeof(parameter_step) * sizeof(parameter_step);

// --- [TYPES] ---------------------------------------------------------------------------

struct Range {
    float low;
    float high;
};

struct Box {
    simd_float2 low;
    simd_float2 high;

    static auto around(simd_float2 reach) -> Box { return {.low = -reach, .high = reach}; }

    static auto around(float radius) -> Box { return around(simd_make_float2(radius, radius)); }

    static auto of(const Range& across, const Range& down) -> Box { return {.low = simd_make_float2(across.low, down.low), .high = simd_make_float2(across.high, down.high)}; }

    static auto point(simd_float2 at) -> Box { return {.low = at, .high = at}; }

    static auto nothing() -> Box { return around(-endless); }

    auto is_nothing() const -> bool { return low.x > high.x || low.y > high.y; }

    auto is_bounded() const -> bool { return std::isfinite(low.x) && std::isfinite(low.y) && std::isfinite(high.x) && std::isfinite(high.y); }

    auto along(std::size_t axis) const -> Range { return {.low = low[axis], .high = high[axis]}; }

    auto joined(const Box& other) const -> Box { return {.low = simd_min(low, other.low), .high = simd_max(high, other.high)}; }

    auto met(const Box& other) const -> Box { return {.low = simd_max(low, other.low), .high = simd_min(high, other.high)}; }

    auto scaled(float factor) const -> Box { return factor > 0.0F ? Box{.low = factor * low, .high = factor * high} : factor < 0.0F ? Box{.low = factor * high, .high = factor * low} : Box{}; }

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
    Box delay{};

    static auto nothing() -> Move { return {.place = Box::nothing(), .way = Box::nothing(), .delay = Box::nothing()}; }

    auto joined(const Move& other) const -> Move { return {.place = place.joined(other.place), .way = way.joined(other.way), .delay = delay.joined(other.delay)}; }
};

struct Frame {
    simd_float2 extent;

    auto side() const -> float { return std::min(extent.x, extent.y); }

    auto at(packed_float2 share) const -> simd_float2 { return share * extent; }

    auto distances(const Box& from, packed_float2 center) const -> Range {
        const auto [low, high] = from.distances(at(center));
        return {.low = low / side(), .high = high / side()};
    }
};

struct Kind {
    imaging_warp_map_kind code;
    std::size_t size;
    std::size_t row;
    void (*apply)(std::span<const Box>, std::span<Move>, const Frame&, const imaging_warp_map&, std::span<const std::byte>);
};

struct Maps {
    std::uint32_t kinds{};
    std::uint32_t fields{};
    std::uint32_t basis{};
    std::uint32_t count{};
    bool follows{};
};

template <typename Rows, typename Row>
concept Rows_of = std::ranges::bidirectional_range<Rows> && std::same_as<std::ranges::range_value_t<Rows>, Row>;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RECORDS]

auto chains_of(const Steps<imaging_warp_most_moments>& moments [[clang::lifetimebound]]) {
    return moments.bodies() | std::views::transform([](std::span<const std::byte> bytes [[clang::lifetimebound]]) static { return Steps<imaging_warp_most_maps + 1UZ>{bytes}; });
}

auto fields_at(std::span<const std::byte> record [[clang::lifetimebound]], std::size_t offset, std::size_t first, scheduling::Control_name control, std::uint32_t row = 0U, std::size_t prefix = 0UZ)
    -> std::expected<scheduling::Field_view, scheduling_refusal> {
    const auto read = [&] {
        const auto bytes = record.subspan(std::min(std::saturating_sub(offset, prefix), record.size()));
        const auto header = loaded<field_chain_header>(bytes);
        const auto step = [&](std::uint32_t start) { return loaded<field_step>(bytes.subspan(start)); };
        const auto follower = [&](std::uint32_t start) { return loaded<field_follower>(bytes.subspan(start)); };
        const auto size = header.bytes + sizeof(shading_texture_table) * header.pictures;
        return every(within(control, offset, prefix + first, prefix + record.size(), row),
            within(control, offset % field_alignment, 0, 0, row),
            within(control, size <= bytes.size() && field_chain_fits(header, step, follower), true, true, row))
            .transform([&] { return scheduling::Field_view{.header = header, .bytes = bytes.first(header.bytes)}; });
    };
    return offset == 0UZ ? scheduling::Field_view{} : read();
}

template <typename Row>
auto rows_of(std::span<const std::byte> record) {
    const auto listed = record.subspan(std::min(first_row, record.size()));
    const auto count = std::min(std::size_t{loaded<imaging_warp_rows>(record).count}, listed.size() / sizeof(Row));
    return std::views::indices(count) | std::views::transform([listed](std::size_t index) { return loaded<Row>(listed.subspan(index * sizeof(Row), sizeof(Row))); });
}

auto cells_of(const Box& part) {
    const auto size = (part.high - part.low) / static_cast<float>(cuts);
    return std::views::indices(cuts * cuts) | std::views::transform([first = part.low, size](std::size_t index) {
        const auto row = index / cuts;
        const auto low = first + size * simd_make_float2(static_cast<float>(index % cuts), static_cast<float>(row));
        return Box{.low = low, .high = low + size};
    });
}

// --- [MOVES]

auto carried(const Box& from, const Box& way) -> Move { return {.place = from + way, .way = way}; }

auto landed(const Box& from, const Box& place) -> Move { return {.place = place, .way = place - from}; }

auto stated(const Box& from, packed_float2 farthest, const Frame& frame) -> Move {
    const auto known = farthest.x > 0.0F || farthest.y > 0.0F;
    return carried(from, known ? Box::around(farthest).scaled(frame.side()) : Box::around(endless));
}

auto projected(const Box& from, const packed_float4x4& matrix) -> Move {
    const auto corner = [&](simd_float2 at) {
        const auto seen = at.x * matrix.rows[0] + at.y * matrix.rows[1] + matrix.rows[3];
        const auto depth = seen.w;
        const auto place = seen.xy / depth;
        return std::pair{Move{.place = Box::point(place), .way = Box::point(place - at), .delay = Box::point(seen.zz)}, depth};
    };
    const std::array corners{corner(from.low), corner(simd_make_float2(from.high.x, from.low.y)), corner(simd_make_float2(from.low.x, from.high.y)), corner(from.high)};
    const auto [place, way, delay] = std::ranges::fold_left(corners | std::views::keys, Move::nothing(), &Move::joined);
    const auto [nearest, farthest] = std::ranges::minmax(corners | std::views::values);
    const auto visible = [&] {
        const auto root = std::sqrt(farthest / nearest);
        return Move{.place = place, .way = way + Box::around((root - 1.0F) / (root + 1.0F) * (place.high - place.low)), .delay = delay};
    };
    const auto beyond = farthest > 0.0F ? Box::around(endless) : Box::nothing();
    return nearest > 0.0F ? visible() : Move{.place = beyond, .way = beyond, .delay = delay};
}

auto moved(const Box& from, const imaging_warp_homography& plane, const Frame&) -> Move { return projected(from, plane.matrix); }

auto moved(const Box& from, const imaging_warp_picture& picture, const Frame& frame) -> Move {
    const auto move = stated(from, picture.farthest, frame);
    const auto lags = std::ranges::any_of(picture.gain.rows, [](packed_float4 row) static { return row.z != 0.0F; });
    return lags ? Move{.place = move.place, .way = move.way, .delay = Box::around(endless)} : move;
}

auto moved(const Box& from, const imaging_warp_motion& motion, const Frame& frame) -> Move { return stated(from, motion.farthest, frame); }

auto moved(const Box& from, const imaging_warp_polar& polar, const Frame& frame) -> Move {
    constexpr auto greatest_swell = 0.2105F;
    const auto side = frame.side();
    const auto center = Box::point(frame.at(polar.center));
    const auto zoom = std::exp2(-polar.zoom);
    const auto zoomed = center + (from - center).scaled(zoom);
    const auto strip = polar.unrolling == imaging_warp_unrolling_strip;
    const auto reach = strip ? std::max(from.farthest().y / (2.0F * frame.extent.y), 0.0F) * zoom : frame.distances(zoomed, polar.center).high;
    const auto outer = polar.radius > 0.0F ? polar.radius : 0.5F;
    const auto winds = polar.power != 0.0F || polar.spiral != 0.0F || polar.repeat > 0.0F;
    const auto grown = [&] {
        return outer * std::exp(((1.0F + polar.power) * std::log(std::max(reach, std::numeric_limits<float>::min()) / outer)) + (std::abs(polar.spiral) * std::numbers::pi_v<float>));
    };
    const auto wound = !winds ? reach : polar.repeat > 0.0F ? outer : 1.0F + polar.power > 0.0F ? grown() : endless;
    const auto whole = strip || winds || polar.mirrors > 0U;
    const auto settled = whole ? center + Box::around(side * wound) : zoomed;
    const auto unheld = simd_abs(simd_make_float2(1.0F - polar.held.x, 1.0F - polar.held.y)) / side;
    const auto offset = settled - center;
    const auto along = Box{.low = offset.low * unheld, .high = offset.high * unheld}.distances(simd_make_float2(0.0F, 0.0F));
    const auto fallen = polar.falloff > 0.0F && !whole ? 1.0F - std::pow(std::min(along.low / outer, 1.0F), 1.0F / polar.falloff) : 1.0F;
    const auto twisted = std::min(std::abs(polar.turn) * fallen * fallen * (3.0F - (2.0F * fallen)), 2.0F) * std::min(whole ? wound : along.high, polar.radius);
    const auto bent = along.low < polar.radius ? side * (twisted + (greatest_swell * std::abs(polar.swell) * polar.radius)) : 0.0F;
    const auto place = settled + Box::around(bent);
    const auto rolled = [&] { return Box{.high = simd_make_float2(frame.extent.x, 2.0F * frame.distances(place, polar.center).high * frame.extent.y)}; };
    return polar.unrolling == imaging_warp_unrolling_disc ? landed(from, rolled()) : !whole && polar.zoom == 0.0F ? carried(from, Box::around(bent)) : landed(from, place);
}

auto moved(const Box& from, const imaging_warp_waves& waves, const Frame& frame) -> Move {
    const auto distance = frame.distances(from, waves.center).low;
    const auto fade = std::exp(-distance * waves.decay) * (waves.radius > 0.0F ? std::max(1.0F - (distance / waves.radius), 0.0F) : 1.0F);
    const auto height = waves.count > 0U ? frame.side() * fade * std::max(std::abs(waves.amplitude.x), std::abs(waves.amplitude.y)) : 0.0F;
    return carried(from, Box::around(height * simd_abs(waves.amount)));
}

auto moved(const Box& from, const imaging_warp_turbulence& turbulence, const Frame& frame) -> Move { return carried(from, Box::around(simd_abs(turbulence.amount)).scaled(frame.side())); }

auto moved(const Box& from, const imaging_warp_edges& edges, const Frame& frame) -> Move {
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

auto summed(const Box& from, std::ranges::input_range auto rows, const Frame& frame, auto reach) -> Move {
    const auto total = frame.side() * std::ranges::fold_left(rows, 0.0F, [&](float held, const auto& row) { return held + reach(row, frame.distances(from, row.center)); });
    return carried(from, Box::around(total));
}

auto moved(const Box& from, Rows_of<imaging_warp_ripple> auto ripples, const Frame& frame) -> Move {
    return summed(from, ripples, frame, [](const imaging_warp_ripple& ripple, const Range& distance) static {
        const auto front = ripple.speed * ripple.age;
        return front > distance.low ? std::abs(ripple.amplitude) * std::exp(-ripple.decay * std::max(front - distance.high, 0.0F)) : 0.0F;
    });
}

auto moved(const Box& from, Rows_of<imaging_warp_pole> auto poles, const Frame& frame) -> Move {
    return summed(from, poles, frame, [](const imaging_warp_pole& pole, const Range& distance) static {
        return pole.core > 0.0F ? std::hypot(pole.strength, pole.circulation) * std::pow(pole.core / std::max(distance.low, pole.core), pole.exponent) : 0.0F;
    });
}

auto moved(const Box& from, Rows_of<imaging_warp_stroke> auto strokes, const Frame& frame) -> Move {
    return std::ranges::fold_left(strokes | std::views::reverse, carried(from, {}), [&](const Move& held, const imaging_warp_stroke& stroke) {
        const auto brush = Box::point(frame.at(stroke.center)) + Box::around(0.5F * simd_abs(stroke.travel) + stroke.radius).scaled(frame.side());
        const auto way = Box::around(imaging_warp_stroke_farthest(stroke)).scaled(frame.side());
        return brush.met(held.place).is_nothing() ? held : Move{.place = held.place + way, .way = held.way + way};
    });
}

auto moved(const Box& from, Rows_of<imaging_warp_face> auto faces, const Frame&) -> Move {
    return landed(from, std::ranges::fold_left(faces, Box::nothing(), [&](const Box& held, const imaging_warp_face& face) {
        const auto onto = projected(from, face.onto).place;
        return held.joined(onto.is_bounded() ? projected(onto, face.shown).place : onto);
    }));
}

auto moved(const Box& from, const imaging_warp_lens& lens, const Frame& frame) -> Move {
    constexpr auto sites = 5UZ;
    const auto size_of = [](const shading_camera_lens& seen) static { return simd_make_float2(static_cast<float>(seen.width), static_cast<float>(seen.height)); };
    const auto turn = simd_quaternion(simd_make_float4(lens.turn.x, lens.turn.y, lens.turn.z, lens.turn.w));
    const auto shown = [&](std::size_t index) {
        const auto row = index / sites;
        const auto share = simd_make_float2(static_cast<float>(index % sites), static_cast<float>(row)) / static_cast<float>(sites - 1UZ);
        const auto pixel = (from.low + (from.high - from.low) * share) * size_of(lens.output) / frame.extent;
        const auto ahead = shading_camera_direction(lens.output, packed_float2{pixel.x, pixel.y});
        const auto taken = simd_act(turn, simd_make_float3(ahead.x, ahead.y, ahead.z));
        const auto point = shading_camera_image_point(lens.input, packed_float3{.x = taken.x, .y = taken.y, .z = taken.z});
        return simd_make_float2(point.x, point.y) * frame.extent / size_of(lens.input);
    };
    std::array<simd_float2, sites * sites> points{};
    std::ranges::transform(std::views::indices(points.size()), points.begin(), shown);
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
    return landed(from, place + Box::around(margin));
}

// --- [CHAINS]

static_assert(imaging_warp_edge_black == shading_texture_wrap_transparent_black + 1U && imaging_warp_edge_clamp == shading_texture_wrap_clamp + 1U
              && imaging_warp_edge_periodic == shading_texture_wrap_periodic + 1U && imaging_warp_edge_mirror == shading_texture_wrap_mirror + 1U);

auto edged(const Range& place, std::uint32_t edge, float size) -> Range {
    const Range whole{.low = 0.0F, .high = size};
    const auto inside = place.low >= 0.0F && place.high <= size;
    const auto turned_back = [&] {
        const auto period = 2.0F * size;
        const auto start = place.low - period * std::floor(place.low / period);
        const auto end = start + (place.high - place.low);
        return end <= period ? Range{.low = std::min(start, period - end), .high = std::min({end, period - start, size})} : whole;
    };
    switch (static_cast<imaging_warp_edge>(edge)) {
    case imaging_warp_edge_open:
        return place;
    case imaging_warp_edge_black:
        return {.low = std::max(place.low, -0.5F), .high = std::min(place.high, size + 0.5F)};
    case imaging_warp_edge_clamp:
        return {.low = std::clamp(place.low, 0.0F, size), .high = std::clamp(place.high, 0.0F, size)};
    case imaging_warp_edge_periodic:
        return inside ? place : whole;
    case imaging_warp_edge_mirror:
        return inside ? place : std::isfinite(place.low) && std::isfinite(place.high) ? turned_back() : whole;
    }
    std::unreachable();
}

auto edged(const Box& place, std::uint32_t across, std::uint32_t down, const Frame& frame) -> Box {
    return Box::of(edged(place.along(0UZ), across, frame.extent.x), edged(place.along(1UZ), down, frame.extent.y));
}

auto passed(const Box& cell, const Move& held, const Move& next, const imaging_warp_map& map, const Frame& frame) -> Move {
    const auto way = next.way.scaled(map.share);
    const auto straight = held.place + way;
    const auto mixed = [&] { return (held.place.scaled(1.0F - map.share) + next.place.scaled(map.share)).met(straight); };
    const auto partial = [&] { return (map.share > 0.0F && map.share < 1.0F ? mixed() : straight).joined(held.place); };
    const auto kept = edged(map.share == 1.0F ? next.place.met(straight) : partial(), map.across, map.down, frame);
    const auto bent = kept - held.place;
    const auto along = [&](imaging_warp_edge edge, std::size_t axis) { return (edge == imaging_warp_edge_open || edge == imaging_warp_edge_black ? way : bent).along(axis); };
    return {.place = kept, .way = (held.way + Box::of(along(map.across, 0UZ), along(map.down, 1UZ))).met(kept - cell), .delay = held.delay + next.delay.scaled(map.share)};
}

auto parted(const Move& move, const imaging_warp_sampling& sampling, const Frame& frame) -> Box {
    const auto share = sampling.fringe != 0.0F ? std::abs(sampling.share * sampling.fringe) * std::pow(2.0F * frame.distances(move.place, sampling.axis).high, sampling.fringe_power) : 0.0F;
    const auto offset = (move.place - Box::point(frame.at(sampling.axis))).farthest();
    const auto reach = std::abs(sampling.dispersion) * move.way.farthest() + share * offset;
    return Box::around(reach);
}

auto reads_of(const Box& cell, const Move& whole, const imaging_warp_sampling& sampling, const Frame& frame) -> Move {
    const auto way = whole.way.scaled(sampling.share).joined({});
    const Move shared{.place = sampling.share == 1.0F ? whole.place : cell + way, .way = way, .delay = whole.delay.scaled(sampling.share)};
    const auto spread = parted(shared, sampling, frame) + Box::around(imaging_warp_filter_reach(sampling));
    const auto across_seam = [&](shading_texture_wrap edge, float feather, std::size_t axis) {
        const auto [low, high] = (shared.place + spread).along(axis);
        return edge == shading_texture_wrap_periodic && (feather > 0.0F || low < 0.0F || high > frame.extent[axis]) ? frame.extent[axis] : 0.0F;
    };
    const auto around = spread + Box::around(simd_make_float2(across_seam(sampling.across, sampling.feather, 0UZ), across_seam(sampling.down, 0.0F, 1UZ)));
    const auto place = edged(shared.place + around, std::to_underlying(sampling.across) + 1U, std::to_underlying(sampling.down) + 1U, frame);
    return shared.place.is_nothing() || place.is_nothing() ? Move::nothing() : Move{.place = place, .way = shared.way + around, .delay = shared.delay};
}

// --- [KINDS]

auto moved(const Box& from, const imaging_warp_map&, const Frame&) -> Move { return carried(from, {}); }

template <typename Header, auto Read = loaded<Header>>
constexpr auto warp_kind(imaging_warp_map_kind code, std::size_t row = 0UZ) -> Kind {
    const auto apply = [](std::span<const Box> cells, std::span<Move> moves, const Frame& frame, const imaging_warp_map& map, std::span<const std::byte> record) static {
        const auto input = Read(record);
        const auto whole = Box::around(endless);
        std::ranges::transform(cells, moves, moves.begin(), [&](const Box& cell, const Move& held) {
            const auto next = [&] { return held.place.is_bounded() ? moved(held.place, input, frame) : Move{.place = whole, .way = whole, .delay = whole}; };
            return held.place.is_nothing() ? held : passed(cell, held, next(), map, frame);
        });
    };
    return {.code = code, .size = sizeof(Header), .row = row, .apply = apply};
}

constexpr std::array known_kinds{
#define WARP_STATED(name) warp_kind<imaging_warp_##name>(imaging_warp_map_kind_##name),
#define WARP_LISTED(name) warp_kind<imaging_warp_rows, rows_of<imaging_warp_##name>>(imaging_warp_map_kind_##name##s, sizeof(imaging_warp_##name)),
    WARP_MAPS(WARP_STATED, WARP_STATED, WARP_LISTED)
#undef WARP_STATED
#undef WARP_LISTED
};

// --- [PLANS]

auto accepted(const imaging_warp& warp, const scheduling_request& request, const auto& chains) -> std::expected<Maps, scheduling_refusal> {
    constexpr auto planes = (1U << std::uint32_t{imaging_warp_most_planes}) - 1U;
    constexpr double farthest = std::numeric_limits<std::int32_t>::max();
    const auto& sampling = warp.sampling;
    const auto& region = sampling.region;
    const auto finished = request.wanted == 0U ? 1U : request.wanted & planes;
    const auto located = [&] { return every(within("sampling.region.right", region.right, region.left + 1.0, farthest), within("sampling.region.bottom", region.bottom, region.top + 1.0, farthest)); };
    const auto fits = [](Maps held, std::span<const std::byte> bytes) static {
        const auto map = loaded<imaging_warp_map>(bytes);
        const auto row = held.count + 1U;
        return within("moments.maps.kind", std::to_underlying(map.kind), 0U, std::to_underlying(known_kinds.back().code), row)
            .and_then([&] {
                const auto& kind = known_kinds[map.kind];
                const auto rows = kind.row != 0UZ ? loaded<imaging_warp_rows>(bytes).count : 0U;
                const auto room = kind.row != 0UZ ? (bytes.size() - std::min(bytes.size(), first_row)) / kind.row : 0UZ;
                const auto motion = [&] {
                    const auto movement = loaded<imaging_warp_motion>(bytes);
                    return motion_span(movement.field, movement.plane.handle != 0U, "moments.maps.field.span", row);
                };
                return every(within("moments.maps.bytes", bytes.size(), kind.size, bytes.size(), row),
                    within("moments.maps.count", rows, 0, std::min(room, std::size_t{imaging_warp_most_rows}), row),
                    kind.code == imaging_warp_map_kind_motion ? motion() : std::expected<void, scheduling_refusal>{})
                    .and_then([&] { return fields_at(bytes, map.fields, kind.row == 0UZ ? kind.size : first_row + rows * kind.row, "moments.maps.fields", row); });
            })
            .transform([&](const scheduling::Field_view& fields) {
                const auto kind = 1U << std::to_underlying(map.kind);
                const auto basis = [&] {
                    const auto stated = std::to_underlying(loaded<imaging_warp_turbulence>(bytes).noise.basis) + 1U;
                    return map.fields == 0U && ((held.kinds & kind) == 0U || stated == held.basis) ? stated : 0U;
                };
                return Maps{
                    .kinds = held.kinds | kind,
                    .fields = held.fields | fields.kinds().value,
                    .basis = map.kind == imaging_warp_map_kind_turbulence ? basis() : held.basis,
                    .count = row,
                    .follows = held.follows || map.fields != 0U
                };
            });
    };
    const auto recalled = [&](const imaging_warp_frame& frame, std::uint32_t row) {
        return motion_span(frame.field, sampling.frames > 1U && row % sampling.frames != 0U && frame.motion.handle != 0U, "frames.field.span", row);
    };
    const auto frames = borrowed(warp.frames, warp.frame_count);
    const auto placed = [&](Maps maps) {
        return every(within("plane_count", borrowed(warp.contents, warp.plane_count).size(), std::bit_width(finished), imaging_warp_most_planes),
            within("frame_count", frames.size(), warp.plane_count * sampling.frames, warp.plane_count * sampling.frames),
            scheduling::each_row(frames, recalled),
            within("placement.moment", warp.placement.moment, 0, sampling.moments - 1.0),
            request.wanted >> imaging_warp_role_places != 0U ? located() : std::expected<void, scheduling_refusal>{},
            request.wanted >> imaging_warp_role_regions != 0U ? within_limits(warp, warp.regions) : std::expected<void, scheduling_refusal>{})
            .transform([&] { return maps; });
    };
    return every(scheduling::sized(request),
        within_limits(warp, warp.sampling, warp.placement),
        scheduling::inside_whole(sampling, request),
        within("moments", chains.size(), sampling.moments, sampling.moments),
        scheduling::each_row(chains,
            [](const auto& chain, std::uint32_t row) static {
                return every(within("moments.maps", chain.bodies().size(), 0, imaging_warp_most_maps, row), within("moments.bytes", chain.starts().back(), chain.bytes(), chain.bytes(), row));
            }))
        .and_then([&] { return data::outcomes::fold(chains, Maps{}, [&](Maps held, const auto& chain) { return data::outcomes::fold(chain.bodies(), held, fits); }); })
        .and_then(placed);
}

auto bounds_of(const imaging_warp_sampling& sampling, const auto& chains, packed_float2 extent, imaging_warp_box part) -> imaging_warp_bounds {
    const Frame frame{.extent = extent};
    std::array<Box, cuts * cuts> cells{};
    std::ranges::copy(cells_of({.low = part.low, .high = part.high}), cells.begin());
    const auto reads = [&](const Box& cell, const Move& move) { return reads_of(cell, move, sampling, frame); };
    const auto found = std::ranges::fold_left(chains, Move::nothing(), [&](const Move& held, const auto& chain) {
        std::array<Move, cuts * cuts> moves{};
        std::ranges::transform(cells, moves.begin(), [](const Box& cell) static { return carried(cell, {}); });
        std::ranges::for_each(chain.bodies() | std::views::take(imaging_warp_most_maps), [&](std::span<const std::byte> record) {
            const auto map = loaded<imaging_warp_map>(record);
            const auto kind = data::outcomes::at(std::span{known_kinds}, map.kind);
            kind.value_or(warp_kind<imaging_warp_map>(map.kind)).apply(cells, moves, frame, map, record);
        });
        return std::ranges::fold_left(std::views::zip_transform(reads, cells, moves), held, &Move::joined);
    });
    const auto farthest = simd_clamp(found.way.farthest(), simd_make_float2(0.0F, 0.0F), frame.extent);
    const auto back = [last = static_cast<float>(std::max(sampling.frames, 1U) - 1U)](float delay) { return std::clamp(delay, 0.0F, last); };
    return {.source = {.low = found.place.low, .high = found.place.high}, .farthest = farthest, .delay = {back(found.delay.low.x), back(found.delay.high.x)}};
}

auto reach_of(const imaging_warp_sampling& sampling, const auto& chains, const scheduling_request& request) -> Reach {
    const auto [width, height] = region_extent(sampling.region);
    const packed_float2 extent{static_cast<float>(width), static_cast<float>(height)};
    const auto shown = simd_make_float2(static_cast<float>(sampling.whole.x), static_cast<float>(sampling.whole.y)) / extent;
    const auto low = simd_make_float2(static_cast<float>(sampling.origin.x), static_cast<float>(sampling.origin.y)) / shown;
    const auto high = low + simd_make_float2(static_cast<float>(request.width), static_cast<float>(request.height)) / shown;
    const auto farthest = bounds_of(sampling, chains, extent, {.low = low, .high = high}).farthest;
    const auto along = [](float way, float side, float scale) static { return way < side ? scheduling::texels(way * scale) : scheduling::everywhere.across; };
    return {.across = along(farthest.x, extent.x, shown.x), .down = along(farthest.y, extent.y, shown.y)};
}

auto planned(const imaging_warp& warp, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto moments = borrowed(static_cast<const std::byte*>(warp.moments), warp.bytes);
    const Steps<imaging_warp_most_moments> records{moments, warp.sampling.moments};
    const auto chains = chains_of(records);
    const auto fields = fields_at(moments, warp.sampling.fields, records.starts().back(), "sampling.fields", 0U, sizeof(warp.sampling));
    return fields.and_then([&](const auto&) { return accepted(warp, request, chains); }).transform([&](Maps maps) {
        Plan plan{request, imaging_warp_role_plane};
        auto sampling = warp.sampling;
        sampling.whole = scheduling::whole_of(sampling, request);
        const auto known = sampling.region.right > sampling.region.left && sampling.region.bottom > sampling.region.top;
        const auto frames = borrowed(warp.frames, warp.frame_count);
        const auto recalled = sampling.frames > 1U && std::ranges::any_of(frames, [](const imaging_warp_frame& frame) static { return frame.motion.handle != 0U; });
        const auto reach = known && !recalled && !maps.follows && sampling.fields == 0U ? reach_of(sampling, chains, request) : scheduling::everywhere;
        const auto present = [](Resource output) static { return output != Resource::none; };
        const auto traced = [&](const scheduling_pass& pass, std::span<const Resource> outputs, const auto& settings, std::uint32_t contents = 0U) {
            const auto read = [&] {
                std::vector<Record> parameters{};
                parameters.reserve(2UZ);
                parameters.emplace_back(sampling, moments);
                parameters.emplace_back(settings);
                return scheduling::Reads{
                    .records = std::move(parameters),
                    .constants =
                        {constant(imaging_warp_constant_contents, contents),
                            constant(imaging_warp_constant_kinds, maps.kinds),
                            constant(imaging_warp_constant_basis, maps.basis),
                            constant(imaging_warp_constant_followed, maps.follows),
                            fields->form(),
                            constant(field_kinds_constant, maps.fields | fields->kinds().value),
                            constant(imaging_warp_constant_filter, sampling.sampling),
                            constant(imaging_warp_constant_sequence, sampling.frames > 1U),
                            constant(imaging_warp_constant_softened, sampling.softened.handle != 0U),
                            constant(imaging_warp_constant_exposure, sampling.moments > 1U)},
                    .reached = reach
                };
            };
            const auto reads = std::ranges::any_of(outputs, present) ? std::optional{read()} : std::nullopt;
            std::ranges::for_each(reads, [&](const scheduling::Reads& inputs) { plan.update(pass, outputs, inputs, scheduling_access_written); });
        };
        const auto contents = borrowed(warp.contents, warp.plane_count);
        std::array<Resource, imaging_warp_most_planes> targets{};
        const auto planes = std::span{targets}.first(contents.size());
        std::ranges::for_each(std::views::indices(static_cast<std::uint32_t>(contents.size())),
            [&](std::uint32_t role) { planes[role] = contents[role] != imaging_warp_content_none ? plan.wanted(role, plan.picture()) : Resource::none; });
        const auto held = std::ranges::fold_left(std::views::indices(planes.size()), 0U, [&](std::uint32_t bits, std::size_t index) {
            return planes[index] != Resource::none ? bits | std::to_underlying(contents[index]) << 4U * index : bits;
        });
        const auto traces = 5.0F * static_cast<float>(maps.count);
        const auto reads = static_cast<float>(sampling.taps) * static_cast<float>(std::ranges::count_if(planes, present));
        traced({.function = "imaging_warp", .weight = traces + reads}, planes, frames, held);

        const std::array places{plan.wanted(imaging_warp_role_places, plan.picture(scheduling_format_rgba32_float))};
        traced({.function = "imaging_warp_places", .weight = traces / static_cast<float>(sampling.moments)}, places, warp.placement);

        const auto tiles = [side = std::max(warp.regions.tile, 1U)](std::uint32_t pixels) { return (pixels - 1U) / side + 1U; };
        const auto tiled = [&](scheduling_format format) {
            auto content = plane(format, tiles(request.width), tiles(request.height));
            content.step = warp.regions.tile;
            return content;
        };
        const std::array bounds{plan.wanted(imaging_warp_role_regions, tiled(scheduling_format_rgba32_float)), plan.wanted(imaging_warp_role_delays, tiled(scheduling_format_rg32_float))};
        traced({.function = "imaging_warp_regions", .weight = traces * static_cast<float>(warp.regions.cuts * warp.regions.cuts)}, bounds, warp.regions);
        return plan;
    });
}

}

// --- [INTERFACE]

SCHEDULING_PLAN(imaging_warp, imaging_warp, warp)

extern "C" auto imaging_warp_reach(const imaging_warp_sampling* sampling, const void* moments __attribute__((noescape)), std::size_t bytes, packed_float2 extent, imaging_warp_box part) noexcept
    -> imaging_warp_bounds {
    const Steps<imaging_warp_most_moments> records{borrowed(static_cast<const std::byte*>(moments), bytes), sampling->moments};
    return bounds_of(*sampling, chains_of(records), extent, part);
}

extern "C" auto imaging_warp_strokes_farthest(const imaging_warp_brushing* brushing) noexcept -> packed_float2 {
    const auto& work = brushing->work;
    const Frame frame{.extent = work.width > 0U ? simd_make_float2(static_cast<float>(work.width), static_cast<float>(work.height)) : simd_make_float2(1.0F, 1.0F)};
    const auto strokes = borrowed(brushing->strokes, work.count);
    const auto cells = cells_of({.high = frame.extent});
    return std::ranges::fold_left(cells, simd_make_float2(0.0F, 0.0F), [&](simd_float2 held, const Box& cell) { return simd_max(held, moved(cell, strokes, frame).way.farthest()); }) / frame.side();
}

}
