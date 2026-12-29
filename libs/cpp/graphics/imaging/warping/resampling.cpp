#include "resampling.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/imaging/motion.hxx"
#include "graphics/imaging/records.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/camera.h"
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

struct Chain {
    std::span<const std::byte> bytes;
    std::vector<std::size_t> starts;

    auto maps() const {
        return starts | std::views::pairwise_transform([this](std::size_t start, std::size_t end) { return bytes.subspan(start + sizeof(parameter_step), end - start - sizeof(parameter_step)); });
    }
};

struct Kind {
    imaging_warp_map_kind code;
    std::size_t size;
    std::size_t row;
    Move (*move)(const Box& from, std::span<const std::byte> record, const Frame& frame);
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RECORDS]

auto chains_of(std::span<const std::byte> moments, std::uint32_t count) -> std::vector<Chain> {
    const auto chain = [moments](std::size_t start, std::size_t end) {
        const auto bytes = moments.subspan(start + sizeof(parameter_step), end - start - sizeof(parameter_step));
        return Chain{.bytes = bytes, .starts = step_starts(bytes, imaging_warp_most_maps + 1UZ)};
    };
    return step_starts(moments, std::min(count, std::uint32_t{imaging_warp_most_moments})) | std::views::pairwise_transform(chain) | std::ranges::to<std::vector>();
}

template <typename Row>
auto rows_of(std::span<const std::byte> record) -> std::vector<Row> {
    const auto listed = record.subspan(std::min(first_row, record.size()));
    const auto count = std::min(std::size_t{loaded<imaging_warp_rows>(record).count}, listed.size() / sizeof(Row));
    return std::views::indices(count) | std::views::transform([listed](std::size_t index) { return loaded<Row>(listed.subspan(index * sizeof(Row))); }) | std::ranges::to<std::vector>();
}

auto cell_of(const Box& part, std::size_t index) -> Box {
    const auto size = (part.high - part.low) / static_cast<float>(cuts);
    const auto row = index / cuts;
    const auto low = part.low + size * simd_make_float2(static_cast<float>(index % cuts), static_cast<float>(row));
    return {.low = low, .high = low + size};
}

// --- [MOVES]

auto carried(const Box& from, const Box& way) -> Move { return {.place = from + way, .way = way}; }

auto landed(const Box& from, const Box& place) -> Move { return {.place = place, .way = place - from}; }

auto stated(const Box& from, packed_float2 farthest, const Frame& frame) -> Move {
    const auto known = farthest.x > 0.0F || farthest.y > 0.0F;
    return carried(from, known ? Box::around(farthest.x, farthest.y).scaled(frame.side()) : Box::around(endless, endless));
}

auto projected(const Box& from, const packed_float4x4& matrix) -> Move {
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

auto moved(const Box& from, const imaging_warp_homography& plane, const Frame&) -> Move { return projected(from, plane.matrix); }

auto moved(const Box& from, const imaging_warp_picture& picture, const Frame& frame) -> Move {
    const auto move = stated(from, picture.farthest, frame);
    const auto lags = std::ranges::any_of(picture.gain.rows, [](packed_float4 row) static { return row.z != 0.0F; });
    return lags ? Move{.place = move.place, .way = move.way, .delay = Box::around(endless, endless)} : move;
}

auto moved(const Box& from, const imaging_warp_motion& motion, const Frame& frame) -> Move { return stated(from, motion.farthest, frame); }

auto moved(const Box& from, const imaging_warp_polar& polar, const Frame& frame) -> Move {
    constexpr auto greatest_swell = 0.2105F;
    const auto side = frame.side();
    const auto center = Box::point(frame.at(polar.center));
    const auto zoomed = center + (from - center).scaled(std::exp2(-polar.zoom));
    const auto strip = polar.unrolling == imaging_warp_unrolling_strip;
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
    const auto bent = along.low < polar.radius ? side * (twisted + (greatest_swell * std::abs(polar.swell) * polar.radius)) : 0.0F;
    const auto place = settled + Box::around(bent, bent);
    const auto rolled = Box::of({.low = 0.0F, .high = frame.extent.x}, {.low = 0.0F, .high = 2.0F * frame.distances(place, polar.center).high * frame.extent.y});
    const auto still = !whole && polar.zoom == 0.0F;
    return polar.unrolling == imaging_warp_unrolling_disc ? landed(from, rolled) : still ? carried(from, Box::around(bent, bent)) : landed(from, place);
}

auto moved(const Box& from, const imaging_warp_waves& waves, const Frame& frame) -> Move {
    const auto distance = frame.distances(from, waves.center).low;
    const auto fade = std::exp(-distance * waves.decay) * (waves.radius > 0.0F ? std::max(1.0F - (distance / waves.radius), 0.0F) : 1.0F);
    const auto height = waves.count > 0U ? frame.side() * fade * std::max(std::abs(waves.amplitude.x), std::abs(waves.amplitude.y)) : 0.0F;
    return carried(from, Box::around(height * std::abs(waves.amount.x), height * std::abs(waves.amount.y)));
}

auto moved(const Box& from, const imaging_warp_turbulence& turbulence, const Frame& frame) -> Move {
    return carried(from, Box::around(std::abs(turbulence.amount.x), std::abs(turbulence.amount.y)).scaled(frame.side()));
}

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

template <typename Row, typename Reach>
auto summed(const Box& from, std::span<const Row> rows, const Frame& frame, Reach reach) -> Move {
    const auto total = frame.side() * std::ranges::fold_left(rows, 0.0F, [&](float held, const Row& row) { return held + reach(row, frame.distances(from, row.center)); });
    return carried(from, Box::around(total, total));
}

auto moved(const Box& from, std::span<const imaging_warp_ripple> ripples, const Frame& frame) -> Move {
    return summed(from, ripples, frame, [](const imaging_warp_ripple& ripple, const Range& distance) static {
        const auto front = ripple.speed * ripple.age;
        return front > distance.low ? std::abs(ripple.amplitude) * std::exp(-ripple.decay * std::max(front - distance.high, 0.0F)) : 0.0F;
    });
}

auto moved(const Box& from, std::span<const imaging_warp_pole> poles, const Frame& frame) -> Move {
    return summed(from, poles, frame, [](const imaging_warp_pole& pole, const Range& distance) static {
        return pole.core > 0.0F ? std::hypot(pole.strength, pole.circulation) * std::pow(pole.core / std::max(distance.low, pole.core), pole.exponent) : 0.0F;
    });
}

auto moved(const Box& from, std::span<const imaging_warp_stroke> strokes, const Frame& frame) -> Move {
    return std::ranges::fold_left(strokes | std::views::reverse, carried(from, Box::around(0.0F, 0.0F)), [&](const Move& held, const imaging_warp_stroke& stroke) {
        const auto brush =
            Box::point(frame.at(stroke.center)) + Box::around((0.5F * std::abs(stroke.travel.x)) + stroke.radius, (0.5F * std::abs(stroke.travel.y)) + stroke.radius).scaled(frame.side());
        const auto farthest = imaging_warp_stroke_farthest(stroke);
        const auto way = Box::around(farthest.x, farthest.y).scaled(frame.side());
        return brush.met(held.place).is_nothing() ? held : Move{.place = held.place + way, .way = held.way + way};
    });
}

auto moved(const Box& from, std::span<const imaging_warp_face> faces, const Frame&) -> Move {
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

// --- [KINDS]

#define WARP_STATED(name, type) \
    Kind{.code = imaging_warp_map_kind_##name, .size = sizeof(type), .row = 0UZ, .move = [](const Box& from, std::span<const std::byte> record, const Frame& frame) static { \
             return moved(from, loaded<type>(record), frame); \
         }},
#define WARP_LISTED(name, type) \
    Kind{.code = imaging_warp_map_kind_##name, .size = sizeof(imaging_warp_rows), .row = sizeof(type), .move = [](const Box& from, std::span<const std::byte> record, const Frame& frame) static { \
             return moved(from, std::span<const type>{rows_of<type>(record)}, frame); \
         }},

constexpr std::array known_kinds{WARP_MAPS(WARP_STATED, WARP_STATED, WARP_LISTED)};

#undef WARP_STATED
#undef WARP_LISTED

auto kind_of(imaging_warp_map_kind code) -> std::optional<const Kind&> {
    const auto index = std::to_underlying(code);
    return index < known_kinds.size() ? std::optional<const Kind&>{known_kinds[index]} : std::nullopt;
}

// --- [CHAINS]

static_assert(imaging_warp_edge_black == shading_texture_wrap_transparent_black + 1U && imaging_warp_edge_clamp == shading_texture_wrap_clamp + 1U
              && imaging_warp_edge_periodic == shading_texture_wrap_periodic + 1U && imaging_warp_edge_mirror == shading_texture_wrap_mirror + 1U);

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

auto chained(const Box& cell, const Chain& chain, const Frame& frame) -> Move {
    const auto everywhere = Box::around(endless, endless);
    return std::ranges::fold_left(chain.maps() | std::views::take(imaging_warp_most_maps), carried(cell, Box::around(0.0F, 0.0F)), [&](const Move& held, std::span<const std::byte> record) {
        const auto map = loaded<imaging_warp_map>(record);
        const auto passed = [&] {
            const auto stepped = [&](const Kind& kind) { return kind.move(held.place, record, frame); };
            const auto next = held.place.is_bounded() ? kind_of(loaded<imaging_warp_map>(record).kind).transform(stepped).value_or(carried(held.place, Box::around(0.0F, 0.0F)))
                                                      : Move{.place = everywhere, .way = everywhere, .delay = everywhere};
            const auto way = next.way.scaled(map.share);
            const auto straight = held.place + way;
            const auto mixed = held.place.scaled(1.0F - map.share) + next.place.scaled(map.share);
            const auto partly = map.share > 0.0F && map.share < 1.0F ? mixed.met(straight) : straight;
            const auto kept = edged(map.share == 1.0F ? next.place.met(straight) : partly.joined(held.place), map.across, map.down, frame);
            const auto bent = kept - held.place;
            const auto along = [&](std::uint32_t edge, std::size_t axis) { return (edge == imaging_warp_edge_open || edge == imaging_warp_edge_black ? way : bent).along(axis); };
            return Move{.place = kept, .way = (held.way + Box::of(along(map.across, 0UZ), along(map.down, 1UZ))).met(kept - cell), .delay = held.delay + next.delay.scaled(map.share)};
        };
        return held.place.is_nothing() ? held : passed();
    });
}

auto parted(const Move& move, const imaging_warp_sampling& sampling, const Frame& frame) -> Box {
    const auto away = 2.0F * frame.distances(move.place, sampling.axis).high;
    const auto share = sampling.fringe != 0.0F ? std::abs(sampling.share * sampling.fringe) * std::pow(away, sampling.fringe_power) : 0.0F;
    const auto offset = (move.place - Box::point(frame.at(sampling.axis))).farthest();
    const auto reach = std::abs(sampling.dispersion) * move.way.farthest() + share * offset;
    return Box::around(reach.x, reach.y);
}

auto reads_of(const Box& cell, const Chain& chain, const imaging_warp_sampling& sampling, const Frame& frame) -> Move {
    const auto whole = chained(cell, chain, frame);
    const auto way = whole.way.scaled(sampling.share).joined(Box::around(0.0F, 0.0F));
    const Move shared{.place = sampling.share == 1.0F ? whole.place : cell + way, .way = way, .delay = whole.delay.scaled(sampling.share)};
    const auto spread = parted(shared, sampling, frame) + Box::around(imaging_warp_filter_reach(sampling), imaging_warp_filter_reach(sampling));
    const auto across_seam = [&](shading_texture_wrap edge, float feather, std::size_t axis) {
        const auto [low, high] = (shared.place + spread).along(axis);
        return edge == shading_texture_wrap_periodic && (feather > 0.0F || low < 0.0F || high > frame.extent[axis]) ? frame.extent[axis] : 0.0F;
    };
    const auto around = spread + Box::around(across_seam(sampling.across, sampling.feather, 0UZ), across_seam(sampling.down, 0.0F, 1UZ));
    const auto place = edged(shared.place + around, std::to_underlying(sampling.across) + 1U, std::to_underlying(sampling.down) + 1U, frame);
    return shared.place.is_nothing() || place.is_nothing() ? Move::nothing() : Move{.place = place, .way = shared.way + around, .delay = shared.delay};
}

// --- [PLANS]

auto accepted(const imaging_warp& warp, const scheduling_request& request, std::span<const Chain> chains) -> std::expected<void, scheduling_refusal> {
    constexpr auto planes = (1U << std::uint32_t{imaging_warp_most_planes}) - 1U;
    constexpr double farthest = std::numeric_limits<std::int32_t>::max();
    const auto& sampling = warp.sampling;
    const auto& region = sampling.region;
    const auto finished = request.wanted == 0U ? 1U : request.wanted & planes;
    const auto located = [&] { return every(within("sampling.region.right", region.right, region.left + 1.0, farthest), within("sampling.region.bottom", region.bottom, region.top + 1.0, farthest)); };
    const auto fits = [](std::span<const std::byte> map, std::uint32_t row) static {
        const auto code = loaded<imaging_warp_map>(map).kind;
        const auto kind = kind_of(code);
        const auto rows = kind && kind->row != 0UZ ? loaded<imaging_warp_rows>(map).count : 0U;
        const auto size = kind ? kind->size : 0UZ;
        const auto room = kind && kind->row != 0UZ ? (map.size() - std::min(map.size(), first_row)) / kind->row : 0UZ;
        const auto motion = [&] {
            const auto movement = loaded<imaging_warp_motion>(map);
            return motion_span(movement.field, movement.plane.handle != 0U, "moments.maps.field.span", row);
        };
        return every(within("moments.maps.kind", std::to_underlying(code), known_kinds.front().code, known_kinds.back().code, row),
            within("moments.maps.bytes", map.size(), size, map.size(), row),
            within("moments.maps.count", rows, 0, std::min(room, std::size_t{imaging_warp_most_rows}), row),
            code == imaging_warp_map_kind_motion ? motion() : std::expected<void, scheduling_refusal>{});
    };
    const auto recalled = [&](const imaging_warp_frame& frame, std::uint32_t row) {
        return motion_span(frame.field, sampling.frames > 1U && row % sampling.frames != 0U && frame.motion.handle != 0U, "frames.field.span", row);
    };
    return every(scheduling::sized(request),
        within_limits(warp, warp.sampling, warp.placement),
        scheduling::inside_whole(sampling, request),
        within("moments", chains.size(), sampling.moments, sampling.moments),
        scheduling::each_row(chains,
            [](const Chain& chain, std::uint32_t row) static {
                return every(within("moments.maps", chain.maps().size(), 0, imaging_warp_most_maps, row), within("moments.bytes", chain.starts.back(), chain.bytes.size(), chain.bytes.size(), row));
            }),
        scheduling::each_row(chains | std::views::transform(&Chain::maps) | std::views::join, fits),
        within("plane_count", borrowed(warp.contents, warp.plane_count).size(), std::bit_width(finished), imaging_warp_most_planes),
        within("frame_count", borrowed(warp.frames, warp.frame_count).size(), warp.plane_count * sampling.frames, warp.plane_count * sampling.frames),
        scheduling::each_row(borrowed(warp.frames, warp.frame_count), recalled),
        within("placement.moment", warp.placement.moment, 0, sampling.moments - 1.0),
        request.wanted >> imaging_warp_role_places != 0U ? located() : std::expected<void, scheduling_refusal>{},
        request.wanted >> imaging_warp_role_regions != 0U ? within_limits(warp, warp.regions) : std::expected<void, scheduling_refusal>{});
}

auto bounds_of(const imaging_warp_sampling& sampling, std::span<const Chain> chains, packed_float2 extent, imaging_warp_box part) -> imaging_warp_bounds {
    const Frame frame{.extent = simd_make_float2(extent.x, extent.y)};
    const auto drawn = Box::of({.low = part.low.x, .high = part.high.x}, {.low = part.low.y, .high = part.high.y});
    const auto found = std::ranges::fold_left(std::views::indices(cuts * cuts * chains.size()), Move::nothing(), [&](const Move& held, std::size_t index) {
        return held.joined(reads_of(cell_of(drawn, index / chains.size()), chains[index % chains.size()], sampling, frame));
    });
    const auto farthest = simd_clamp(found.way.farthest(), simd_make_float2(0.0F, 0.0F), frame.extent);
    const auto lasting = found.delay.along(0UZ);
    return {
        .source = {.low = {found.place.low.x, found.place.low.y}, .high = {found.place.high.x, found.place.high.y}},
        .farthest = {farthest.x, farthest.y},
        .delay = {std::max(lasting.low, 0.0F), std::min(lasting.high, static_cast<float>(std::max(sampling.frames, 1U) - 1U))}
    };
}

auto reach_of(const imaging_warp_sampling& sampling, std::span<const Chain> chains, const scheduling_request& request) -> Reach {
    const auto& region = sampling.region;
    const packed_float2 extent{static_cast<float>(region.right - region.left), static_cast<float>(region.bottom - region.top)};
    const auto shown = simd_make_float2(static_cast<float>(sampling.whole.x), static_cast<float>(sampling.whole.y)) / simd_make_float2(extent.x, extent.y);
    const auto low = simd_make_float2(static_cast<float>(sampling.origin.x), static_cast<float>(sampling.origin.y)) / shown;
    const auto high = low + simd_make_float2(static_cast<float>(request.width), static_cast<float>(request.height)) / shown;
    const auto farthest = bounds_of(sampling, chains, extent, {.low = {low.x, low.y}, .high = {high.x, high.y}}).farthest;
    const auto along = [](float way, float side, float scale) static { return way < side ? scheduling::texels(way * scale) : scheduling::everywhere.across; };
    return {.across = along(farthest.x, extent.x, shown.x), .down = along(farthest.y, extent.y, shown.y)};
}

auto planned(const imaging_warp& warp, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto moments = borrowed(static_cast<const std::byte*>(warp.moments), warp.bytes);
    const auto chains = chains_of(moments, warp.sampling.moments);
    return accepted(warp, request, chains).transform([&] {
        Plan plan{request, imaging_warp_role_plane};
        auto sampling = warp.sampling;
        sampling.whole = scheduling::whole_of(sampling, request);
        const auto maps = chains | std::views::transform(&Chain::maps) | std::views::join | std::views::transform([](std::span<const std::byte> map) static {
            return loaded<imaging_warp_map>(map);
        }) | std::ranges::to<std::vector>();
        const auto kinds = std::ranges::fold_left(maps, 0U, [](std::uint32_t held, const imaging_warp_map& map) static { return held | 1U << std::to_underlying(map.kind); });
        const auto follows = sampling.fields != 0U || std::ranges::any_of(maps, [](const imaging_warp_map& map) static { return map.fields != 0U; });
        const auto known = sampling.region.right > sampling.region.left && sampling.region.bottom > sampling.region.top;
        const auto frames = borrowed(warp.frames, warp.frame_count);
        const auto recalled = sampling.frames > 1U && std::ranges::any_of(frames, [](const imaging_warp_frame& frame) static { return frame.motion.handle != 0U; });
        const auto reach = known && !recalled && !follows ? reach_of(sampling, chains, request) : scheduling::everywhere;
        const auto traced = [&](const char* function, std::span<const Resource> outputs, std::array<std::uint32_t, 2> grid, float weight, Record settings, std::uint32_t contents = 0U) {
            plan.update({.function = function, .grid = {grid[0], grid[1], 1U}, .cut = scheduling_axis_flags_all, .weight = weight},
                outputs,
                {.records = {Record{sampling, moments}, std::move(settings)},
                    .constants =
                        {constant(imaging_warp_constant_contents, contents),
                            constant(imaging_warp_constant_kinds, kinds),
                            constant(imaging_warp_constant_followed, follows),
                            constant(imaging_warp_constant_filter, std::to_underlying(sampling.sampling)),
                            constant(imaging_warp_constant_sequence, sampling.frames > 1U),
                            constant(imaging_warp_constant_softened, sampling.softened.handle != 0U)},
                    .reached = reach},
                scheduling_access_written);
        };
        const auto wanted = [&](std::uint32_t role, const scheduling_resource& content) { return plan.wants(role) ? plan.result(role, content) : Resource::none; };
        const auto contents = borrowed(warp.contents, warp.plane_count);
        const auto planes = std::views::enumerate(contents) | std::views::transform([&](const auto& row) {
            const auto& [role, content] = row;
            return content != imaging_warp_content_none ? wanted(static_cast<std::uint32_t>(role), plan.picture(scheduling_format_any)) : Resource::none;
        }) | std::ranges::to<std::vector>();
        const auto held = std::ranges::fold_left(std::views::indices(planes.size()), 0U, [&](std::uint32_t bits, std::size_t index) {
            return planes[index] != Resource::none ? bits | std::to_underlying(contents[index]) << 4U * index : bits;
        });
        const auto traces = 5.0F * static_cast<float>(maps.size());
        const auto reads = static_cast<float>(sampling.taps) * static_cast<float>(planes.size() - static_cast<std::size_t>(std::ranges::count(planes, Resource::none)));
        traced("imaging_warp", planes, {request.width, request.height}, traces + reads, Record{frames}, held);

        const std::array places{wanted(imaging_warp_role_places, plan.picture(scheduling_format_rgba32_float))};
        traced("imaging_warp_places", places, {request.width, request.height}, traces / static_cast<float>(sampling.moments), Record{warp.placement});

        const auto tiles = [side = std::max(warp.regions.tile, 1U)](std::uint32_t pixels) { return (pixels - 1U) / side + 1U; };
        const auto tiled = [&](scheduling_format format) {
            auto content = plane(format, tiles(request.width), tiles(request.height));
            content.step = warp.regions.tile;
            return content;
        };
        const std::array bounds{wanted(imaging_warp_role_regions, tiled(scheduling_format_rgba32_float)), wanted(imaging_warp_role_delays, tiled(scheduling_format_rg32_float))};
        traced("imaging_warp_regions", bounds, {tiles(request.width), tiles(request.height)}, traces * static_cast<float>(warp.regions.cuts * warp.regions.cuts), Record{warp.regions});
        return plan;
    });
}

}

// --- [INTERFACE]

extern "C" auto imaging_warp_plan(const imaging_warp* warp, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*warp, *request); }, storage, size, refusal);
}

extern "C" auto imaging_warp_reach(const imaging_warp_sampling* sampling, const void* moments, std::size_t bytes, packed_float2 extent, imaging_warp_box part) noexcept -> imaging_warp_bounds {
    return bounds_of(*sampling, chains_of(borrowed(static_cast<const std::byte*>(moments), bytes), sampling->moments), extent, part);
}

extern "C" auto imaging_warp_strokes_farthest(const imaging_warp_brushing* brushing) noexcept -> packed_float2 {
    const auto& work = brushing->work;
    const Frame frame{.extent = work.width > 0U ? simd_make_float2(static_cast<float>(work.width), static_cast<float>(work.height)) : simd_make_float2(1.0F, 1.0F)};
    const auto strokes = borrowed(brushing->strokes, work.count);
    const auto farthest = std::ranges::fold_left(std::views::indices(cuts * cuts), simd_make_float2(0.0F, 0.0F), [&](simd_float2 held, std::size_t index) {
        return simd_max(held, moved(cell_of({.low = simd_make_float2(0.0F, 0.0F), .high = frame.extent}, index), strokes, frame).way.farthest());
    }) / frame.side();
    return {farthest.x, farthest.y};
}

}
