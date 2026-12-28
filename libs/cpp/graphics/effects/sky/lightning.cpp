#include "lightning.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <limits>
#include <numbers>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/fields/branches.h"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/vectors.h"

namespace graphics::effects {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto unbounded = std::numeric_limits<double>::max();
constexpr auto channel_forks = 7U;
constexpr auto faintest = 0x1p-10;

enum class Use : std::uint32_t { width, chance, place, side, length, pause, current };

// --- [TYPES] ---------------------------------------------------------------------------

struct Draws {
    std::uint32_t field;
    float drift;

    explicit Draws(const field_branch_bends& bends)
        : field{~mixed_word(mixed_word(mixed_word(std::bit_cast<std::uint32_t>(bends.seed.seed)) ^ bends.seed.draw) ^ bends.seed.stream)}, drift{bends.drift} {}

    auto steady(std::uint32_t row, Use use, std::uint32_t knot = 0U) const -> float {
        return std::ldexp(static_cast<float>(mixed_word(mixed_word(mixed_word(field ^ row) ^ std::to_underlying(use)) ^ knot) >> 8U), -24);
    }

    auto varied(std::uint32_t row, Use use) const -> float {
        const auto knot = std::floor(drift);
        const auto share = drift - knot;
        const auto drawn = [&](float place) { return (2.0F * steady(row, use, static_cast<std::uint32_t>(static_cast<std::int32_t>(place)))) - 1.0F; };
        return std::lerp(drawn(knot), drawn(knot + 1.0F), share * share * (3.0F - (2.0F * share)));
    }
};

struct Branch {
    std::size_t first;
    std::size_t count;
};

struct Growth {
    effect_lightning_channel channel;
    Draws draws;
    float pace;
    std::vector<field_branch_station> rows;
    std::vector<Branch> branches;

    auto along(const Branch& branch) const -> std::span<const field_branch_station> { return std::span{rows}.subspan(branch.first, branch.count); }

    auto at(const Branch& branch, float share) const -> std::size_t {
        const auto path = along(branch);
        const auto place = std::lerp(path.front().distance, path.back().distance, share);
        return branch.first + static_cast<std::size_t>(std::ranges::distance(path.begin(), std::ranges::lower_bound(path.first(path.size() - 1U), place, {}, &field_branch_station::distance)));
    }

    auto forked(std::uint32_t number) && -> Growth;
};

struct Stroke {
    double start;
    double light;
};

struct Shine {
    float flash;
    float afterglow;
};

struct Moment {
    Shine channel;
    Shine forks;
    float front;
};

struct Bolt {
    std::vector<field_branch_station> rows;
    Moment moment;
};

struct Piece {
    std::size_t first;
    std::size_t last;
    float length;
    float area;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto placed(packed_float3 position) -> simd_float3 { return simd_make_float3(position.x, position.y, position.z); }

auto packed(simd_float3 position) -> packed_float3 { return {.x = position.x, .y = position.y, .z = position.z}; }

auto directed(simd_float3 way) -> simd_float3 {
    const auto length = simd_length(way);
    return length > 0.0F ? way / length : simd_float3{};
}

auto beside(simd_float3 way) -> simd_float3 { return directed(simd_cross(std::abs(way.x) < 0.6F ? simd_make_float3(1.0F, 0.0F, 0.0F) : simd_make_float3(0.0F, 1.0F, 0.0F), way)); }

auto mixed(const packed_float3& first, float one, const packed_float3& second, float other) -> packed_float3 {
    return {.x = (first.x * one) + (second.x * other), .y = (first.y * one) + (second.y * other), .z = (first.z * one) + (second.z * other)};
}

auto greatest(const packed_float3& color) -> float { return std::max({color.x, color.y, color.z}); }

// --- [GROWTH]

auto bent(std::span<const field_branch_station> guide, const field_branch_bends& bends) -> std::vector<field_branch_station> {
    std::vector<field_branch_station> rows(field_branches_bend(guide.data(), guide.size(), &bends, nullptr, 0UZ));
    field_branches_bend(guide.data(), guide.size(), &bends, rows.data(), rows.size());
    return rows;
}

auto Growth::forked(std::uint32_t number) && -> Growth {
    const auto on_channel = number < channel_forks;
    const auto level = static_cast<std::uint32_t>(std::bit_width(number + 1U));
    const auto spaced = static_cast<float>((2U * (number + 1U)) - (1U << level) + 1U) / static_cast<float>(1U << level);
    const auto turns = (std::numbers::phi_v<float> * static_cast<float>(number / channel_forks)) + draws.steady(number, Use::place);
    const auto share = on_channel ? spaced : 0.25F + (0.5F * (turns - std::floor(turns)));
    const auto parent = branches[on_channel ? 0U : 1U + (number % channel_forks)];
    const auto made = [&] {
        const auto root = at(parent, share);
        const auto& anchor = rows[root];
        const auto start = placed(anchor.position);
        const auto heading = directed(placed(rows[at(parent, std::min(share + 0.125F, 1.0F))].position) - placed(rows[at(parent, std::max(share - 0.125F, 0.0F))].position));
        const auto facing = directed(placed(channel.bends.facing));
        const auto around = 2.0F * std::numbers::pi_v<float> * draws.steady(number, Use::side);
        const auto across = beside(heading);
        const auto free = (std::cos(around) * across) + (std::sin(around) * simd_cross(heading, across));
        const auto side = simd_length_squared(facing) > 0.0F ? (number % 2U == 0U ? 1.0F : -1.0F) * directed(simd_cross(facing, heading)) : free;
        const auto longer = 0.5F * draws.varied(number, Use::length);
        const auto turn = channel.spread * (1.0F - longer);
        const auto path = along(parent);
        const auto length = channel.fork_length * (path.back().distance - path.front().distance) * (1.0F + longer);
        const auto end = start + (length * ((std::cos(turn) * heading) + (std::sin(turn) * side)));
        const std::array guide{
            field_branch_station{.position = anchor.position, .distance = anchor.distance, .order = anchor.order + 1U},
            field_branch_station{.position = packed(end), .parent = 1U, .order = anchor.order + 1U}
        };
        auto bends = channel.bends;
        bends.depth -= std::min(bends.depth, 2U);
        bends.seed.stream = mixed_word(bends.seed.stream ^ mixed_word(number + 1U));
        auto fork = bent(guide, bends);
        const auto radius = channel.taper * anchor.radius;
        const auto first = rows.size();
        std::ranges::for_each(std::views::enumerate(fork), [&](auto&& row) {
            auto&& [place, station] = row;
            const auto left = 1.0F - (static_cast<float>(place) / static_cast<float>(fork.size() - 1U));
            station.radius = radius * left * left;
            station.arrival = anchor.arrival + (pace * (station.distance - anchor.distance));
            station.parent = static_cast<std::uint32_t>(place > 1 ? first + static_cast<std::size_t>(place) - 1U : root + 1U);
        });
        return fork | std::views::drop(1) | std::ranges::to<std::vector>();
    };
    const auto fork = parent.count > 1U && channel.fork_length > 0.0F && draws.steady(number, Use::chance) < channel.chance ? made() : std::vector<field_branch_station>{};
    branches.push_back({.first = rows.size(), .count = fork.size()});
    rows.append_range(fork);
    return std::move(*this);
}

auto grown(const effect_lightning_channel& channel, std::span<const field_branch_station> way) -> std::vector<field_branch_station> {
    const auto stated = std::ranges::any_of(way, [](float radius) static { return radius > 0.0F; }, &field_branch_station::radius);
    const auto guide = way | std::views::transform([&](field_branch_station station) {
        station.radius = stated ? station.radius : 0.5F * channel.width;
        return station;
    }) | std::ranges::to<std::vector>();
    const Draws draws{channel.bends};
    auto rows = bent(guide, channel.bends);
    std::ranges::for_each(std::views::enumerate(rows), [&](auto&& row) {
        auto&& [place, station] = row;
        station.radius *= 1.0F + (channel.unevenness * draws.varied(static_cast<std::uint32_t>(place), Use::width));
        station.arrival = channel.speed > 0.0F ? rows.front().arrival + ((station.distance - rows.front().distance) / channel.speed) : station.arrival;
    });
    const auto main = static_cast<std::size_t>(std::ranges::distance(rows.begin(), std::ranges::find_if(rows, [](std::uint32_t order) static { return order > 0U; }, &field_branch_station::order)));
    const auto run = [&] {
        const auto path = std::span{rows}.first(main);
        const auto length = path.back().distance - path.front().distance;
        const auto pace = length > 0.0F ? (path.back().arrival - path.front().arrival) / length : 0.0F;
        const auto forks = std::views::indices(std::min(channel.forks, std::uint32_t{effect_lightning_fork_limit}));
        return std::ranges::fold_left(forks,
            Growth{.channel = channel, .draws = draws, .pace = pace, .rows = std::move(rows), .branches = {{.first = 0U, .count = main}}},
            [](Growth held, std::uint32_t number) static { return std::move(held).forked(number); })
            .rows;
    };
    return main > 1U ? run() : rows;
}

// --- [LIGHT]

auto strokes_of(const effect_lightning& lightning, double struck) -> std::vector<Stroke> {
    const auto& flash = lightning.flash;
    const Draws draws{lightning.channel.bends};
    const auto drawn = [&](std::uint32_t stroke, Use use) { return std::exp(double{flash.variety} * ((2.0 * double{draws.steady(stroke, use)}) - 1.0)); };
    std::vector<Stroke> strokes(flash.strokes, Stroke{.start = struck, .light = 1.0});
    std::ranges::for_each(std::views::indices(flash.strokes) | std::views::drop(1), [&](std::uint32_t stroke) {
        strokes[stroke] = {.start = strokes[stroke - 1U].start + (double{flash.pause} * drawn(stroke, Use::pause)), .light = std::pow(double{flash.repeat}, stroke) * drawn(stroke, Use::current)};
    });
    return strokes;
}

auto moment_of(const effect_lightning& lightning, double struck) -> Moment {
    const auto& flash = lightning.flash;
    const auto seconds = double{lightning.seconds};
    const auto shutter = double{lightning.shutter};
    const auto strokes = strokes_of(lightning, struck);
    const auto kept = [&](const Stroke& stroke, float fall) {
        const auto time = std::max(double{fall}, 1e-9);
        const auto sent = [&](double until) { return -time * std::expm1(-std::max(until - stroke.start, 0.0) / time); };
        return stroke.light * (shutter > 0.0 ? (sent(seconds + shutter) - sent(seconds)) / shutter : seconds >= stroke.start ? std::exp((stroke.start - seconds) / time) : 0.0);
    };
    const auto summed = [&](float fall) { return std::ranges::fold_left(strokes, 0.0, [&](double held, const Stroke& stroke) { return held + kept(stroke, fall); }); };
    const auto shown = std::min(seconds + shutter, struck) - std::max(seconds, 0.0);
    const auto leading = double{flash.leader} * (shutter > 0.0 ? std::max(shown, 0.0) / shutter : seconds >= 0.0 && seconds < struck ? 1.0 : 0.0);
    const auto first = [&](float fall) { return double{flash.forks} * kept(strokes.front(), fall); };
    const auto afterglow = double{flash.afterglow};
    return {
        .channel = {.flash = static_cast<float>(summed(flash.decay) + leading), .afterglow = static_cast<float>(afterglow * summed(flash.cooling))},
        .forks = {.flash = static_cast<float>(first(flash.decay) + leading), .afterglow = static_cast<float>(afterglow * first(flash.cooling))},
        .front = static_cast<float>(std::min(seconds + shutter, struck))
    };
}

auto bolt_of(const effect_lightning& lightning) -> Bolt {
    auto rows = grown(lightning.channel, scheduling::listed(lightning.way, lightning.way_count));
    const auto on_way = rows | std::views::take_while([](const field_branch_station& station) static { return station.order == 0U; }) | std::views::transform(&field_branch_station::arrival);
    const auto moment = moment_of(lightning, double{std::ranges::fold_left(on_way, 0.0F, [](float held, float next) static { return std::max(held, next); })});
    return {.rows = std::move(rows), .moment = moment};
}

auto widest_of(std::span<const field_branch_station> rows) -> float { return std::ranges::max(rows | std::views::transform(&field_branch_station::radius)); }

auto light_of(const effect_lightning& lightning, const packed_float3& hot, const Shine& shine) -> packed_float3 {
    return mixed(hot, lightning.light * shine.flash, lightning.gas.cooling, lightning.light * shine.afterglow);
}

auto support_of(double source, double air) -> double {
    const auto reach = std::min(air, 1e12);
    const auto level = source / (faintest * reach);
    const auto nearer = [&](double held, int) { return held - (((held * std::exp(held)) - level) / (std::exp(held) * (held + 1.0))); };
    return reach * std::ranges::fold_left(std::views::indices(16), std::log1p(level), nearer);
}

auto drawing_of(const effect_lightning& lightning, const Bolt& bolt, std::size_t tree_bytes) -> effect_lightning_drawing {
    const auto& moment = bolt.moment;
    const std::array halos{light_of(lightning, lightning.gas.halo, moment.channel), light_of(lightning, lightning.gas.halo, moment.forks)};
    const std::array cores{light_of(lightning, lightning.gas.core, moment.channel), light_of(lightning, lightning.gas.core, moment.forks)};
    const auto widest = widest_of(bolt.rows);
    const auto glow = lightning.air > 0.0F ? lightning.glow : 0.0F;
    const auto source = widest * glow * std::max(greatest(halos[0]), greatest(halos[1]));
    return {
        .view = lightning.view,
        .core = {cores[0], cores[1]},
        .halo = {halos[0], halos[1]},
        .glow = glow,
        .extinction = glow > 0.0F ? 1.0F / lightning.air : 0.0F,
        .support = source > 0.0F ? static_cast<float>(support_of(double{source}, double{lightning.air})) : std::numeric_limits<float>::epsilon(),
        .front = moment.front,
        .brightening = std::exp2(lightning.brightening * moment.channel.flash),
        .widest = widest,
        .tree_bytes = static_cast<std::uint32_t>(tree_bytes),
        .source = lightning.source,
        .destination = lightning.destination
    };
}

auto block_of(const effect_lightning& lightning) -> std::vector<std::byte> {
    const auto bolt = bolt_of(lightning);
    const auto waypoints = bolt.rows | std::views::transform(field_branch_waypoint) | std::ranges::to<std::vector>();
    const auto count = static_cast<std::uint32_t>(waypoints.size());
    const auto tree_bytes = field_tree_size(waypoints.data(), count);
    const auto filled = [&] {
        const auto drawing = drawing_of(lightning, bolt, tree_bytes);
        const auto stations = std::as_bytes(std::span{bolt.rows});
        std::vector<std::byte> block(sizeof(drawing) + tree_bytes + stations.size());
        const std::span room{block};
        std::ranges::copy(std::as_bytes(std::span{&drawing, 1UZ}), room.begin());
        field_tree_write(waypoints.data(), count, std::numbers::pi_v<float>, static_cast<field_tree*>(static_cast<void*>(room.subspan(sizeof(drawing)).data())));
        std::ranges::copy(stations, room.subspan(sizeof(drawing) + tree_bytes).begin());
        return block;
    };
    return tree_bytes > 0UZ ? filled() : std::vector<std::byte>{};
}

// --- [LAMPS]

auto pieces_of(std::span<const field_branch_station> rows, std::size_t first, std::size_t last, std::size_t count) -> std::vector<Piece> {
    const auto widest = std::max(widest_of(rows), std::numeric_limits<float>::min());
    const auto whole = last - first;
    const auto piece = [&](std::size_t place) {
        const auto start = first + (whole * place / count);
        const auto end = first + (whole * (place + 1U) / count);
        return std::ranges::fold_left(rows.subspan(start, end - start), Piece{.first = start, .last = end - 1U, .length = 0.0F, .area = 0.0F}, [&](Piece held, const field_branch_station& to) {
            const auto& from = rows[to.parent - 1U];
            const auto length = simd_distance(placed(to.position), placed(from.position));
            const auto radius = 0.5F * (from.radius + to.radius);
            held.length += length;
            held.area += radius * length * (to.order > 0U ? std::sqrt(std::min(radius / widest, 1.0F)) : 1.0F);
            return held;
        });
    };
    return std::views::indices(count) | std::views::transform(piece) | std::ranges::to<std::vector>();
}

auto lamps_of(const effect_lightning& lightning, std::size_t capacity) -> std::vector<metal_light> {
    const auto bolt = bolt_of(lightning);
    const std::span rows{bolt.rows};
    const auto radiance = std::array{light_of(lightning, lightning.gas.core, bolt.moment.channel), light_of(lightning, lightning.gas.core, bolt.moment.forks)};
    const auto grown_into = [&](std::size_t row) { return rows[row].parent > 0U && rows[row].arrival <= bolt.moment.front; };
    const auto goes_on = [&](std::size_t before, std::size_t row) { return row == before + 1U && rows[row].parent == row && rows[row].order == rows[before].order; };
    const auto shown = std::views::indices(rows.size()) | std::views::filter(grown_into) | std::ranges::to<std::vector>();
    const auto paths =
        shown | std::views::chunk_by(goes_on) | std::views::transform([&](const auto& path) { return pieces_of(rows, path.front(), path.back() + 1U, 1UZ).front(); }) | std::ranges::to<std::vector>();
    const auto is_main = [&](const Piece& path) { return rows[path.last].order == 0U; };
    const auto lit = [&](const Piece& path) { return path.area > 0.0F && greatest(radiance[is_main(path) ? 0U : 1U]) > 0.0F; };

    auto forks = paths | std::views::filter([&](const Piece& path) { return !is_main(path) && lit(path); }) | std::ranges::to<std::vector>();
    std::ranges::sort(forks, std::ranges::greater{}, &Piece::area);
    forks.resize(std::min(forks.size(), capacity / 2U));
    const auto mains = paths | std::views::filter([&](const Piece& path) { return is_main(path) && lit(path); }) | std::ranges::to<std::vector>();
    const auto main_length = std::ranges::fold_left(mains | std::views::transform(&Piece::length), 0.0F, std::plus{});
    const auto room = capacity - forks.size();
    auto pieces = mains
                  | std::views::take(room)
                  | std::views::transform([&](const Piece& path) {
                        const auto spare = static_cast<float>(room - std::min(room, mains.size()));
                        const auto more = static_cast<std::size_t>(spare * path.length / main_length);
                        return pieces_of(rows, path.first, path.last + 1U, std::min(1U + more, path.last + 1U - path.first));
                    })
                  | std::views::join
                  | std::ranges::to<std::vector>();
    pieces.append_range(forks);

    return pieces | std::views::transform([&](const Piece& piece) {
        const auto start = placed(rows[rows[piece.first].parent - 1U].position);
        const auto way = placed(rows[piece.last].position) - start;
        const auto reach = std::max(simd_length(way), std::numeric_limits<float>::min());
        const auto radius = piece.area / piece.length;
        return metal_light{
            .shape = metal_light_shape_tube,
            .center = packed(start + (0.5F * way)),
            .across = packed(0.5F * way),
            .up = packed(radius * beside(directed(way))),
            .radiance = mixed(radiance[is_main(piece) ? 0U : 1U], piece.length / reach, {}, 0.0F)
        };
    }) | std::ranges::to<std::vector>();
}

// --- [PASSES]

auto drawable(const effect_lightning& lightning) -> std::expected<void, scheduling_refusal> {
    const auto count = scheduling::listed(lightning.way, lightning.way_count).size();
    const auto pieces = std::bit_width(std::size_t{field_tree_leaf_limit} / (4U * std::max(count, 1UZ)));
    return within("way_count", static_cast<double>(count), 2.0, static_cast<double>(field_tree_leaf_limit) / 4.0)
        .and_then([&] { return within("channel.width", double{lightning.channel.width}, 0.0, unbounded); })
        .and_then([&] { return within("channel.forks", lightning.channel.forks, 0.0, effect_lightning_fork_limit); })
        .and_then([&] { return within("channel.bends.depth", lightning.channel.bends.depth, 0.0, std::min(static_cast<double>(pieces - 1), 12.0)); })
        .and_then([&] { return within("flash.strokes", lightning.flash.strokes, 1.0, effect_lightning_stroke_limit); })
        .and_then([&] { return within("light", double{lightning.light}, 0.0, unbounded); })
        .and_then([&] { return within("glow", double{lightning.glow}, 0.0, unbounded); })
        .and_then([&] { return within("air", double{lightning.air}, 0.0, std::numeric_limits<double>::infinity()); })
        .and_then([&] { return within("shutter", double{lightning.shutter}, 0.0, unbounded); });
}

auto planned(const effect_lightning& lightning, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return drawable(lightning).transform([&] {
        Plan plan{request, effect_lightning_role_picture};
        const auto content = plane(scheduling_format_any, request.width, request.height);
        const auto scene = plan.supplied(effect_lightning_role_scene, content);
        const auto depth = plan.supplied(effect_lightning_role_depth, content);
        plan.run({.function = "effect_lightning", .weight = 4.0F}, as_role(effect_lightning_role_picture, content), {.resources = {scene, depth}, .records = {Record{block_of(lightning)}}});
        return plan;
    });
}

template <typename Item>
auto written(const std::vector<Item>& items, void* _Nullable storage, std::size_t capacity) -> std::size_t {
#pragma clang unsafe_buffer_usage begin
    const std::span room{static_cast<std::byte*>(storage), storage != nullptr && items.size() <= capacity ? items.size() * sizeof(Item) : 0UZ};
#pragma clang unsafe_buffer_usage end
    std::ranges::copy(std::as_bytes(std::span{items}).first(room.size()), room.begin());
    return items.size();
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto effect_lightning_grow(const effect_lightning_channel* channel, const field_branch_station* way, std::size_t way_count, field_branch_station* grown, std::size_t capacity) noexcept
    -> std::size_t {
    return graphics::effects::written(graphics::effects::grown(*channel, graphics::scheduling::listed(way, way_count)), grown, capacity);
}

extern "C" auto effect_lightning_write(const effect_lightning* lightning, void* block, std::size_t size) noexcept -> std::size_t {
    return graphics::effects::drawable(*lightning) ? graphics::effects::written(graphics::effects::block_of(*lightning), block, size) : 0UZ;
}

extern "C" auto effect_lightning_lamps_read(const effect_lightning* lightning, metal_light* lamps, std::size_t capacity) noexcept -> std::size_t {
    return graphics::effects::drawable(*lightning) ? graphics::effects::written(graphics::effects::lamps_of(*lightning, capacity), lamps, capacity) : 0UZ;
}

extern "C" auto effect_lightning_plan(const effect_lightning* lightning, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::effects::planned(*lightning, *request); }, storage, size, refusal);
}
