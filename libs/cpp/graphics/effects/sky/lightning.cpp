#include "lightning.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <iterator>
#include <limits>
#include <numbers>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/vectors.h"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/camera.h"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/random/hash.h"

namespace graphics::effects {

namespace {

using scheduling::as_role;
using scheduling::every;
using scheduling::Plan;
using scheduling::Record;
using scheduling::within;
using scheduling::within_limits;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto channel_forks = 7U;
constexpr auto faintest = 0x1p-10;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Use : std::uint8_t { width, chance, place, side, length, pause, current };

struct Draws {
    field_branch_bends held;

    explicit Draws(const field_branch_bends& bends)
        : held{bends} {
        held.seed.stream = ~held.seed.stream;
    }

    auto varied(std::uint32_t row, Use use) const -> float { return field_branch_draw(&held, row, 0U, std::to_underlying(use)); }

    auto steady(std::uint32_t row, Use use) const -> float {
        auto still = held;
        still.drift = 0.0F;
        return 0.5F + (0.5F * field_branch_draw(&still, row, 0U, std::to_underlying(use)));
    }
};

struct Branch {
    std::size_t first;
    std::size_t count;
};

struct Shine {
    float flash;
    float afterglow;
};

struct Bolt {
    std::vector<field_branch_station> rows;
    std::array<Shine, 2> shines;
    float widest;
};

struct Piece {
    std::size_t first;
    std::size_t last;
    float length;
    float area;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto mixed(const packed_float3& first, float one, const packed_float3& second, float other) -> packed_float3 {
    return {.x = (first.x * one) + (second.x * other), .y = (first.y * one) + (second.y * other), .z = (first.z * one) + (second.z * other)};
}

auto greatest(const packed_float3& color) -> float { return std::max({color.x, color.y, color.z}); }

// --- [GROWTH]

auto bent(std::span<const field_branch_station> guide, const field_branch_bends& bends) -> std::vector<field_branch_station> {
    std::vector<field_branch_station> rows(field_branches_bend(guide.data(), guide.size(), &bends, nullptr, 0UZ));
    rows.resize(field_branches_bend(guide.data(), guide.size(), &bends, rows.data(), rows.size()));
    return rows;
}

auto forked(const effect_lightning_channel& channel, const Draws& draws, std::span<const field_branch_station> rows, const Branch& parent, std::uint32_t number) -> std::vector<field_branch_station> {
    const auto path = rows.subspan(parent.first, parent.count);
    const auto length = path.back().distance - path.front().distance;
    const auto at = [&](float share) {
        const auto place = path.front().distance + (std::clamp(share, 0.0F, 1.0F) * length);
        return static_cast<std::size_t>(std::ranges::lower_bound(path.first(path.size() - 1U), place, {}, &field_branch_station::distance) - path.begin());
    };
    const auto level = static_cast<std::uint32_t>(std::bit_width(number + 1U));
    const auto spaced = static_cast<float>((2U * (number + 1U)) - (1U << level) + 1U) / static_cast<float>(1U << level);
    const auto passed = number / channel_forks;
    const auto turns = (std::numbers::phi_v<float> * static_cast<float>(passed)) + draws.steady(number, Use::place);
    const auto share = number < channel_forks ? spaced : 0.25F + (0.5F * (turns - std::floor(turns)));
    const auto root = at(share);
    const auto& anchor = path[root];

    const auto heading = mixed(path[at(share + 0.125F)].position, 1.0F, path[at(share - 0.125F)].position, -1.0F);
    const auto longer = 0.5F * draws.varied(number, Use::length);
    const auto turn = (number % 2U == 0U ? 1.0F : -1.0F) * channel.spread * (1.0F - longer);
    const auto toward = field_branch_turned(&channel.bends, heading, turn, 2.0F * std::numbers::pi_v<float> * draws.steady(number, Use::side));
    const auto reach = channel.fork_length * length * (1.0F + longer);
    const auto pace = length > 0.0F ? (path.back().arrival - path.front().arrival) / length : 0.0F;
    const std::array guide{
        field_branch_station{.position = anchor.position, .distance = anchor.distance, .arrival = anchor.arrival, .order = anchor.order + 1U},
        field_branch_station{.position = mixed(anchor.position, 1.0F, toward, reach), .arrival = anchor.arrival + (pace * reach), .parent = 1U, .order = anchor.order + 1U}
    };
    auto bends = channel.bends;
    bends.depth -= std::min(bends.depth, 2U);
    bends.seed.stream ^= shading_mixed_word(number + 1U);
    auto fork = bent(guide, bends);
    std::ranges::for_each(std::views::indices(fork.size()), [&](std::size_t place) {
        const auto left = 1.0F - (static_cast<float>(place) / static_cast<float>(fork.size() - 1U));
        fork[place].radius = channel.taper * anchor.radius * left * left;
        fork[place].parent = static_cast<std::uint32_t>(place > 0U ? rows.size() + place : parent.first + root + 1U);
    });
    return fork;
}

auto grown(const effect_lightning_channel& channel, std::span<const field_branch_station> way) -> std::vector<field_branch_station> {
    const Draws draws{channel.bends};
    const auto stated = std::ranges::any_of(way, [](float radius) static { return radius > 0.0F; }, &field_branch_station::radius);
    auto rows = bent(way, channel.bends);
    std::ranges::for_each(std::views::indices(rows.size()), [&](std::size_t place) {
        auto& station = rows[place];
        station.radius = (stated ? station.radius : 0.5F * channel.width) * (1.0F + (channel.unevenness * draws.varied(static_cast<std::uint32_t>(place), Use::width)));
        station.arrival = channel.speed > 0.0F ? rows.front().arrival + ((station.distance - rows.front().distance) / channel.speed) : station.arrival;
    });
    const auto runs_on = [&](std::size_t place) { return place == 0U || rows[place].parent == place; };
    const auto channel_rows = std::ranges::distance(std::views::indices(rows.size()) | std::views::take_while(runs_on));
    std::vector<Branch> branches{{.first = 0U, .count = static_cast<std::size_t>(channel_rows)}};
    std::ranges::for_each(std::views::indices(std::min(channel.forks, std::uint32_t{effect_lightning_fork_limit})), [&](std::uint32_t number) {
        const auto parent = branches[number < channel_forks ? 0U : 1U + (number % channel_forks)];
        const auto grows = parent.count > 1U && channel.fork_length > 0.0F && draws.steady(number, Use::chance) < channel.chance;
        const auto fork = grows ? forked(channel, draws, rows, parent, number) : std::vector<field_branch_station>{};
        branches.push_back({.first = rows.size(), .count = fork.size()});
        rows.append_range(fork);
    });
    return rows;
}

// --- [LIGHT]

auto bolt_of(const effect_lightning& lightning) -> Bolt {
    struct Sum {
        double start;
        double flash;
        double afterglow;
    };

    const auto& flash = lightning.flash;
    const Draws draws{lightning.channel.bends};
    const auto seconds = double{lightning.seconds};
    const auto shutter = double{lightning.shutter};
    auto rows = grown(lightning.channel, data::outcomes::borrowed(lightning.way, lightning.way_count));
    const auto struck = std::ranges::fold_left(rows, 0.0, [](double held, const field_branch_station& to) static { return to.order > 0U ? held : std::max(held, double{to.arrival}); });
    const auto kept = [&](double start, float fall) {
        const auto time = std::max(double{fall}, 1e-9);
        const auto sent = [&](double until) { return -time * std::expm1(-std::max(until - start, 0.0) / time); };
        return shutter > 0.0 ? (sent(seconds + shutter) - sent(seconds)) / shutter : seconds >= start ? std::exp((start - seconds) / time) : 0.0;
    };
    const auto struck_again = [&](const Sum& held, std::uint32_t stroke) {
        const auto drawn = [&](Use use) { return std::exp(double{flash.variety} * ((2.0 * double{draws.steady(stroke, use)}) - 1.0)); };
        const auto start = held.start + (double{flash.pause} * drawn(Use::pause));
        const auto light = double{flash.repeat} * drawn(Use::current);
        return Sum{.start = start, .flash = held.flash + (light * kept(start, flash.decay)), .afterglow = held.afterglow + (light * kept(start, flash.cooling))};
    };
    const Sum first{.start = struck, .flash = kept(struck, flash.decay), .afterglow = kept(struck, flash.cooling)};
    const auto whole = std::ranges::fold_left(std::views::iota(1U, flash.strokes), first, struck_again);
    const auto shown = std::max(std::min(seconds + shutter, struck) - std::max(seconds, 0.0), 0.0);
    const auto leading = double{flash.leader} * (shutter > 0.0 ? shown / shutter : seconds >= 0.0 && seconds < struck ? 1.0 : 0.0);
    const auto shine = [&](const Sum& sum, double share) {
        return Shine{.flash = static_cast<float>((share * sum.flash) + leading), .afterglow = static_cast<float>(share * double{flash.afterglow} * sum.afterglow)};
    };
    const auto widest = std::ranges::max(rows | std::views::transform(&field_branch_station::radius));
    rows.resize(field_branches_trim(rows.data(), rows.size(), static_cast<float>(std::min(seconds + shutter, struck)), nullptr, rows.data(), rows.size()));
    return {.rows = std::move(rows), .shines = {shine(whole, 1.0), shine(first, double{flash.forks})}, .widest = widest};
}

auto light_of(const effect_lightning& lightning, const packed_float3& hot, const Bolt& bolt) -> std::array<packed_float3, 2> {
    const auto light = [&](const Shine& shine) { return mixed(hot, lightning.light * shine.flash, lightning.gas.cooling, lightning.light * shine.afterglow); };
    return {light(bolt.shines[0]), light(bolt.shines[1])};
}

auto support_of(double source, double air) -> double {
    const auto reach = std::min(air, 1e12);
    const auto level = source / (faintest * reach);
    const auto nearer = [&](double held, int) { return held - (((held * std::exp(held)) - level) / (std::exp(held) * (held + 1.0))); };
    return reach * std::ranges::fold_left(std::views::indices(16), std::log1p(level), nearer);
}

auto block_of(const effect_lightning& lightning) -> Record {
    const auto bolt = bolt_of(lightning);
    const auto waypoints = bolt.rows | std::views::transform(field_branch_waypoint) | std::ranges::to<std::vector>();
    const auto count = static_cast<std::uint32_t>(waypoints.size());
    std::vector<std::byte> tree(field_tree_size(waypoints.data(), count));
    field_tree_write(waypoints.data(), count, std::numbers::pi_v<float>, static_cast<field_tree*>(__builtin_assume_aligned(tree.data(), alignof(field_tree))));

    const auto cores = light_of(lightning, lightning.gas.core, bolt);
    const auto halos = light_of(lightning, lightning.gas.halo, bolt);
    const auto glow = lightning.air > 0.0F ? lightning.glow : 0.0F;
    const auto source = bolt.widest * glow * std::max(greatest(halos[0]), greatest(halos[1]));
    const effect_lightning_drawing drawing{
        .view = lightning.view,
        .core = {cores[0], cores[1]},
        .halo = {halos[0], halos[1]},
        .glow = glow,
        .extinction = glow > 0.0F ? 1.0F / lightning.air : 0.0F,
        .support = source > 0.0F ? static_cast<float>(support_of(double{source}, double{lightning.air})) : std::numeric_limits<float>::epsilon(),
        .brightening = std::exp2(lightning.brightening * bolt.shines[0].flash),
        .widest = bolt.widest,
        .tree_bytes = static_cast<std::uint32_t>(tree.size()),
        .source = lightning.source,
        .destination = lightning.destination
    };
    return Record{drawing, tree, bolt.rows};
}

// --- [LAMPS]

auto lamps_of(const effect_lightning& lightning, std::span<shading_light> lamps) -> std::size_t {
    const auto bolt = bolt_of(lightning);
    const std::span rows{bolt.rows};
    const auto cores = light_of(lightning, lightning.gas.core, bolt);
    const auto radiance = [&](const Piece& piece) { return cores[std::min(rows[piece.last].order, 1U)]; };
    const auto sent = [&](const Piece& piece) { return piece.area * greatest(radiance(piece)); };
    const auto measured = [&](std::size_t first, std::size_t last) {
        return std::ranges::fold_left(rows.subspan(first, last - first + 1U), Piece{.first = first, .last = last, .length = 0.0F, .area = 0.0F}, [&](Piece held, const field_branch_station& to) {
            const auto& from = rows[to.parent - 1U];
            const auto length = to.distance - from.distance;
            const auto radius = 0.5F * (from.radius + to.radius);
            const auto area = radius * length * (to.order > 0U ? std::sqrt(radius / bolt.widest) : 1.0F);
            return Piece{.first = first, .last = last, .length = held.length + length, .area = held.area + area};
        });
    };
    const auto grows = [&](std::size_t row) { return rows[row].parent > 0U; };
    const auto goes_on = [&](std::size_t before, std::size_t row) { return row == before + 1U && rows[row].parent == row && rows[row].order == rows[before].order; };
    auto paths = std::views::indices(rows.size()) | std::views::filter(grows) | std::views::chunk_by(goes_on) | std::views::transform([&](const auto& path) {
        return measured(path.front(), path.back());
    }) | std::ranges::to<std::vector>();
    std::erase_if(paths, [&](const Piece& path) { return !(sent(path) > 0.0F); });

    std::vector<std::size_t> tubes(paths.size());
    const auto places = std::views::indices(paths.size());
    const auto owed = [&](std::size_t path) { return tubes[path] <= paths[path].last - paths[path].first ? sent(paths[path]) / static_cast<float>(tubes[path] + 1U) : 0.0F; };
    std::ranges::for_each(std::views::indices(paths.empty() ? 0UZ : std::min(rows.size(), lamps.size())), [&](std::size_t) {
        const auto next = *std::ranges::max_element(places, {}, owed);
        tubes[next] += owed(next) > 0.0F ? 1U : 0U;
    });

    const auto lamp = [&](const Piece& piece) {
        constexpr field_branch_bends unbound{};
        const auto& start = rows[rows[piece.first].parent - 1U].position;
        const auto& end = rows[piece.last].position;
        const auto way = mixed(end, 0.5F, start, -0.5F);
        const auto reach = std::max(2.0F * std::hypot(way.x, way.y, way.z), std::numeric_limits<float>::min());
        return shading_light{
            .shape = shading_light_shape_tube,
            .center = mixed(start, 0.5F, end, 0.5F),
            .across = way,
            .up = mixed(field_branch_turned(&unbound, way, 0.5F * std::numbers::pi_v<float>, 0.0F), piece.area / piece.length, {}, 0.0F),
            .radiance = mixed(radiance(piece), piece.length / reach, {}, 0.0F)
        };
    };
    const auto pieces = [&](std::size_t path) {
        return std::views::indices(tubes[path]) | std::views::transform([&, path](std::size_t tube) {
            const auto& piece = paths[path];
            const auto boundary = [&](std::size_t index) { return piece.first + ((piece.last + 1U - piece.first) * index / tubes[path]); };
            return tubes[path] == 1U ? piece : measured(boundary(tube), boundary(tube + 1U) - 1U);
        });
    };
    return static_cast<std::size_t>(std::ranges::transform(places | std::views::transform(pieces) | std::views::join, lamps.begin(), lamp).out - lamps.begin());
}

// --- [PASSES]

auto drawable(const effect_lightning& lightning) -> std::expected<void, scheduling_refusal> {
    constexpr auto most = field_tree_leaf_limit / 4U;
    const auto count = lightning.way != nullptr ? lightning.way_count : 0UZ;
    return within("way_count", count, 2U, most)
        .and_then([&] { return every(within("channel.bends.depth", lightning.channel.bends.depth, 0U, std::bit_width(most / count) - 1), within_limits(lightning)); })
        .and_then([&] {
            return scheduling::each_row(
                data::outcomes::borrowed(lightning.way, count), [](const field_branch_station& station, std::uint32_t row) static { return within("way.parent", station.parent, 0U, row - 1U, row); });
        });
}

auto planned(const effect_lightning& lightning, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return every(scheduling::sized(request), drawable(lightning)).transform([&] {
        auto seen = lightning;
        seen.view = shading_camera_part(lightning.view, {}, request.width, request.height);
        Plan plan{request, effect_lightning_role_picture};
        const auto content = plan.picture();
        plan.output({.function = "effect_lightning", .weight = 4.0F},
            as_role(effect_lightning_role_picture, content),
            {.resources = {plan.supplied(effect_lightning_role_scene), plan.supplied(effect_lightning_role_depth)}, .records = {block_of(seen)}, .reach = {scheduling::Reach{}}});
        return plan;
    });
}

}

// --- [INTERFACE]

extern "C" auto effect_lightning_write(const effect_lightning* lightning, void* block __attribute__((noescape)), std::size_t size) noexcept -> std::size_t {
    return scheduling::contain([&] -> std::expected<std::size_t, scheduling::Failure> {
        const auto bytes = drawable(*lightning) ? block_of(*lightning).bytes : std::vector<std::byte>{};
        const auto room = data::outcomes::borrowed(static_cast<std::byte*>(block), size);
        std::ranges::copy(std::span{bytes}.first(bytes.size() <= room.size() ? bytes.size() : 0UZ), room.begin());
        return bytes.size();
    }).value_or(0UZ);
}

extern "C" auto effect_lightning_lamps_read(const effect_lightning* lightning, shading_light* lamps __attribute__((noescape)), std::size_t capacity) noexcept -> std::size_t {
    return scheduling::contain([&] -> std::expected<std::size_t, scheduling::Failure> {
        const auto room = data::outcomes::borrowed(lamps, capacity);
        return !room.empty() && drawable(*lightning) ? lamps_of(*lightning, room) : 0UZ;
    }).value_or(0UZ);
}

SCHEDULING_PLAN(effect_lightning, effect_lightning, lightning)

}
