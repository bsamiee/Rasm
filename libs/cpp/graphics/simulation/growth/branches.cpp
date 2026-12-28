#include "branches.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#include "data/outcomes/traversal.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/fields/branches.h"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/vectors.h"
#include "ground.h"
#include "ground.hpp"
#include "trees.hpp"

namespace graphics::simulation {

namespace {

using data::outcomes::iterate;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto most_places = 1U << 24U;
constexpr auto least_gain = 1.0F / 8.0F;

enum class Use : std::uint32_t { fork, turn, side };

// --- [TYPES] ---------------------------------------------------------------------------

struct Place {
    simd_float3 at;
    float opens;
    float away{std::numeric_limits<float>::infinity()};
    std::uint32_t nearest{field_none};
};

struct Shoot {
    simd_float3 heading;
    std::uint32_t name;
    std::uint32_t children{};
    bool ended{};
};

struct Piece {
    simd_float3 way;
    bool ended{};
};

class Colonization {
public:
    explicit Colonization(const simulation_branch_scene& scene)
        : asked_{scene.parameters},
          ground_{scene.ground, asked_.step},
          draws_{asked_.seed},
          kept_{asked_.persistence > 0.0F ? std::exp(-asked_.step / asked_.persistence) : 0.0F},
          sources_{ground_, asked_.reach},
          pieces_{ground_, asked_.meeting == simulation_branch_meeting_joined ? std::max(asked_.reach, 2.0F * asked_.step) : 2.0F * asked_.step} {
#pragma clang unsafe_buffer_usage begin
        tips_.assign_range(std::span{scene.tips, scene.tip_count});
#pragma clang unsafe_buffer_usage end
        std::ranges::stable_sort(tips_, {}, &simulation_growth_tip::time);
    }

    auto grow() -> std::vector<Grown> {
        const auto interval = double{asked_.step} / double{asked_.speed};
        std::ranges::for_each(std::views::indices(asked_.generations) | std::views::take_while([&](std::uint32_t) { return !over_; }), [&](std::uint32_t generation) {
            sow(generation);
            tick_ = iterate(tick_, [&](std::uint64_t tick) {
                const auto now = static_cast<float>(static_cast<double>(tick) * interval);
                const auto held = grown_.size();
                sprout(now);
                extend(now);
                return next(tick, interval, grown_.size() > held);
            });
        });
        close();
        return std::move(grown_);
    }

private:
    // --- [GROUND]

    auto sow(std::uint32_t generation) -> void {
        scale_ = std::ldexp(1.0F, static_cast<int>(asked_.generations - 1U - generation));
        const auto spacing = scale_ * asked_.spacing;
        const auto count = [&](std::size_t axis) {
            const auto wanted = ground_.size()[axis] / spacing;
            return axis == 2U && ground_.flat() ? 1U : static_cast<std::uint32_t>(std::max(ground_.repeats(axis) ? std::round(wanted) : std::ceil(wanted), 1.0F));
        };
        const std::array counts{count(0U), count(1U), count(2U)};
        const auto pitch = Ground::lanes([&](std::size_t axis) { return ground_.repeats(axis) ? ground_.size()[axis] / static_cast<float>(counts[axis]) : spacing; });
        const auto drawn = [&](std::uint32_t index) {
            const auto x = index % counts[0];
            const auto y = index / counts[0] % counts[1];
            const auto z = index / (counts[0] * counts[1]);
            const auto draw = [&](std::uint32_t lane) { return draws_(x, y, z, generation, lane); };
            const auto at = ground_.laid(pitch * simd_make_float3(static_cast<float>(x) + draw(0U), static_cast<float>(y) + draw(1U), static_cast<float>(z) + draw(2U)));
            return Place{.at = at, .opens = draw(3U) < ground_.openness(at) ? ground_.opening(at) : std::numeric_limits<float>::infinity()};
        };
        places_.assign_range(std::views::indices(counts[0] * counts[1] * counts[2]) | std::views::transform(drawn));
        std::erase_if(places_, [](const Place& place) static { return !std::isfinite(place.opens); });
        live_.assign_range(std::views::indices(static_cast<std::uint32_t>(places_.size())));
        sources_ = Buckets{ground_, scale_ * asked_.reach};
        std::ranges::for_each(live_, [&](std::uint32_t place) { sources_.add(places_[place].at, place); });
        std::ranges::for_each(std::views::indices(static_cast<std::uint32_t>(grown_.size())), [&](std::uint32_t number) { feel(number); });
    }

    // --- [STATIONS]

    auto add(Grown station, Shoot shoot) -> void {
        const auto number = static_cast<std::uint32_t>(grown_.size());
        grown_.push_back(station);
        shoots_.push_back(shoot);
        pieces_.add(station.place, number);
        feel(number);
    }

    auto feel(std::uint32_t number) -> void {
        const auto from = grown_[number].place;
        sources_.near(from, [&](std::uint32_t source) {
            auto& place = places_[source];
            const auto way = ground_.nearest(place.at - from);
            const auto away = simd_length(way);
            const bool nearer = away < scale_ * asked_.reach && away < place.away && ground_.clear(from, way);
            place.nearest = nearer ? number : place.nearest;
            place.away = nearer ? away : place.away;
        });
    }

    auto sprout(float now) -> void {
        const auto due = std::ranges::subrange(tips_.begin() + static_cast<std::ptrdiff_t>(started_), std::ranges::upper_bound(tips_, now, {}, &simulation_growth_tip::time));
        std::ranges::for_each(due, [&](const simulation_growth_tip& tip) {
            add({.place = ground_.laid(placed(tip.position)), .distance = 0.0F, .arrival = tip.time},
                {.heading = unit(ground_.laid(placed(tip.heading))), .name = Draws::keyed(draws_.field, static_cast<std::uint32_t>(started_++))});
        });
    }

    // --- [STEPS]

    auto turned(simd_float3 heading, std::uint32_t name) const -> simd_float3 {
        const auto angle = asked_.wander * std::sqrt(std::min(asked_.step / std::max(asked_.persistence, asked_.step), 1.0F)) * ((2.0F * draws_(name, std::to_underlying(Use::turn))) - 1.0F);
        const auto around = 2.0F * std::numbers::pi_v<float> * draws_(name, std::to_underlying(Use::side));
        const auto least = std::abs(heading.x) < 0.6F ? simd_make_float3(1.0F, 0.0F, 0.0F) : simd_make_float3(0.0F, 1.0F, 0.0F);
        const auto first = ground_.flat() ? simd_make_float3(-heading.y, heading.x, 0.0F) : unit(simd_cross(heading, least));
        const auto side = ground_.flat() ? first : (std::cos(around) * first) + (std::sin(around) * simd_cross(heading, first));
        return (std::cos(angle) * heading) + (std::sin(angle) * side);
    }

    auto crossed(std::uint32_t number, simd_float3 way) const -> std::optional<float> {
        const auto from = grown_[number].place;
        auto first = std::numeric_limits<float>::infinity();
        const auto meet = [&](std::uint32_t piece) {
            const auto parent = grown_[piece].parent;
            const bool other = parent != field_none && parent != number && piece != number;
            const auto met = [&] {
                const auto along = grown_[piece].place - grown_[parent].place;
                const auto start = ground_.nearest(grown_[piece].place - from) - along;
                const auto area = (way.x * along.y) - (way.y * along.x);
                const auto ours = ((start.x * along.y) - (start.y * along.x)) / area;
                const auto theirs = ((start.x * way.y) - (start.y * way.x)) / area;
                return area != 0.0F && ours > 0.0F && ours <= 1.0F && theirs >= 0.0F && theirs <= 1.0F ? ours : std::numeric_limits<float>::infinity();
            };
            first = std::min(first, other ? met() : std::numeric_limits<float>::infinity());
        };
        pieces_.near(from, meet);
        return first <= 1.0F ? std::optional{first} : std::nullopt;
    }

    auto fitted(std::uint32_t number, simd_float3 way, const auto& felt) const -> std::optional<Piece> {
        const auto from = grown_[number].place;
        const bool nears = std::ranges::any_of(felt, [&](const auto& source) {
            const auto before = ground_.nearest(places_[source.second].at - from);
            const auto after = before - way;
            return simd_length(after) <= simd_length(before) - (least_gain * asked_.step) && ground_.clear(from + way, after);
        });
        const auto met = [&]() -> std::optional<Piece> {
            const auto share = ground_.flat() ? crossed(number, way) : std::nullopt;
            return !share ? std::optional{Piece{.way = way}} : asked_.meeting == simulation_branch_meeting_stopped ? std::optional{Piece{.way = *share * way, .ended = true}} : std::nullopt;
        };
        return nears && ground_.clear(from, way) ? met() : std::nullopt;
    }

    auto extend(float now) -> void {
        std::erase_if(live_, [&](std::uint32_t source) { return places_[source].away <= scale_ * asked_.clearance; });
        auto feelings = live_
                        | std::views::filter([&](std::uint32_t source) { return places_[source].nearest != field_none && places_[source].opens <= now; })
                        | std::views::transform([&](std::uint32_t source) { return std::pair{places_[source].nearest, source}; })
                        | std::ranges::to<std::vector>();
        std::ranges::sort(feelings);
        const auto grow_station = [&](auto felt) {
            const auto number = std::ranges::begin(felt)->first;
            const auto shoot = shoots_[number];
            const auto name = Draws::keyed(shoot.name, shoot.children);
            const auto toward = [&](const auto& source) { return ground_.nearest(places_[source.second].at - grown_[number].place); };
            const auto closest = toward(*std::ranges::min_element(felt, {}, [&](const auto& source) { return simd_length(toward(source)); }));
            const auto sought = unit(std::ranges::fold_left(felt, simd_float3{}, [&](simd_float3 held, const auto& source) -> simd_float3 { return held + unit(toward(source)); }));
            const bool starts = grown_[number].parent == field_none;
            const bool free = !shoot.ended && (starts || shoot.children == 0U || draws_(shoot.name, std::to_underlying(Use::fork)) < asked_.forking);
            const bool turns = starts || shoot.children > 0U || simd_dot(unit(closest), shoot.heading) >= kept_;
            const auto steered = turned(unit(((1.0F - kept_) * (sought + ground_.laid(placed(asked_.pull)))) + (kept_ * shoot.heading)), name);
            const auto fitting = [&] {
                return fitted(number, asked_.step * steered, felt).or_else([&] { return turns ? fitted(number, std::min(asked_.step, simd_length(closest)) * unit(closest), felt) : std::nullopt; });
            };
            const auto piece = free ? fitting() : std::nullopt;
            std::ranges::for_each(std::views::repeat(piece.value_or(Piece{}), piece ? 1 : 0), [&](const Piece& found) {
                const auto& from = grown_[number];
                ++shoots_[number].children;
                add({.place = from.place + found.way, .distance = from.distance + simd_length(found.way), .arrival = now, .parent = number},
                    {.heading = unit(found.way), .name = name, .ended = found.ended});
            });
        };
        std::ranges::for_each(feelings | std::views::chunk_by([](const auto& first, const auto& second) static { return first.first == second.first; }), grow_station);
    }

    auto next(std::uint64_t tick, double interval, bool went_on) -> std::optional<std::uint64_t> {
        const auto start = started_ < tips_.size() ? tips_[started_].time : std::numeric_limits<float>::infinity();
        const auto now = static_cast<float>(static_cast<double>(tick) * interval);
        const auto opening =
            std::ranges::fold_left(live_ | std::views::transform([&](std::uint32_t source) { return places_[source].opens; }) | std::views::filter([&](float opens) { return opens > now; }),
                std::numeric_limits<float>::infinity(),
                std::ranges::min);
        const auto event = went_on ? now : std::min(start, opening);
        const auto coming = std::max(static_cast<double>(tick + 1U), std::ceil(double{event} / interval));
        over_ = grown_.size() >= asked_.most || (std::isfinite(event) && coming * interval > double{asked_.duration});
        return std::isfinite(event) && !over_ ? std::optional{static_cast<std::uint64_t>(coming)} : std::nullopt;
    }

    // --- [LOOPS]

    auto apart(std::uint32_t first, std::uint32_t second) const -> bool {
        const auto walked = iterate(std::pair{first, second}, [&](const std::pair<std::uint32_t, std::uint32_t>& at) -> std::optional<std::pair<std::uint32_t, std::uint32_t>> {
            const auto [one, other] = at;
            const auto way = (grown_[first].distance - grown_[one].distance) + (grown_[second].distance - grown_[other].distance);
            const bool deeper = one > other;
            const auto parent = grown_[deeper ? one : other].parent;
            return one == other || way > 2.0F * asked_.reach || parent == field_none ? std::nullopt : std::optional{deeper ? std::pair{parent, other} : std::pair{one, parent}};
        });
        return walked.first != walked.second;
    }

    auto close() -> void {
        const auto ends = std::views::indices(static_cast<std::uint32_t>(asked_.meeting == simulation_branch_meeting_joined ? grown_.size() : 0U))
                          | std::views::filter([&](std::uint32_t number) { return shoots_[number].children == 0U; })
                          | std::ranges::to<std::vector>();
        const auto across = ends | std::views::transform([&](std::uint32_t number) {
            struct Found {
                std::uint32_t from;
                std::uint32_t other{field_none};
                simd_float3 way{};
                float length;
                float arrival{std::numeric_limits<float>::infinity()};
            };
            Found nearest{.from = number, .length = asked_.reach};
            pieces_.near(grown_[number].place, [&](std::uint32_t other) {
                const auto way = ground_.nearest(grown_[other].place - grown_[number].place);
                const auto length = simd_length(way);
                const bool nearer = length > 0.0F && length < nearest.length && apart(number, other) && ground_.clear(grown_[number].place, way);
                nearest = nearer ? Found{.from = number, .other = other, .way = way, .length = length, .arrival = std::max(grown_[number].arrival + (length / asked_.speed), grown_[other].arrival)}
                                 : nearest;
            });
            return nearest;
        }) | std::ranges::to<std::vector>();
        std::ranges::for_each(across | std::views::filter([&](const auto& found) { return found.arrival <= asked_.duration && found.other != field_none; }), [&](const auto& found) {
            const auto& from = grown_[found.from];
            grown_.push_back({.place = from.place + found.way, .distance = from.distance + found.length, .arrival = found.arrival, .parent = found.from});
        });
    }

    simulation_branch_parameters asked_;
    Ground ground_;
    Draws draws_;
    float kept_;
    float scale_{1.0F};
    std::vector<Place> places_{};
    Buckets sources_;
    Buckets pieces_;
    std::vector<simulation_growth_tip> tips_{};
    std::vector<std::uint32_t> live_{};
    std::vector<Grown> grown_{};
    std::vector<Shoot> shoots_{};
    std::size_t started_{};
    std::uint64_t tick_{};
    bool over_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto grown(const simulation_branch_scene& scene) -> std::expected<std::vector<field_branch_station>, scheduling_refusal> {
    constexpr auto least = double{std::numeric_limits<float>::min()};
    constexpr auto unbounded = double{std::numeric_limits<float>::max()};
    const auto& asked = scene.parameters;
    const auto& size = scene.ground.domain.size;
    return within("parameters.step", double{asked.step}, least, unbounded)
        .and_then([&] { return bounded(scene.ground, asked.step); })
        .and_then([&] {
            const auto share = double{size.x} * double{size.y} / double{most_places};
            return within("parameters.spacing", double{asked.spacing}, size.z < asked.step ? std::sqrt(share) : std::cbrt(share * double{size.z}), unbounded);
        })
        .and_then([&] { return within("parameters.clearance", double{asked.clearance}, double{asked.step} / 2.0, unbounded); })
        .and_then([&] { return within("parameters.reach", double{asked.reach}, double{asked.clearance}, unbounded); })
        .and_then([&] { return within("parameters.speed", double{asked.speed}, least, unbounded); })
        .and_then([&] { return within("parameters.duration", double{asked.duration}, 0.0, std::numeric_limits<double>::infinity()); })
        .and_then([&] { return within("parameters.persistence", double{asked.persistence}, 0.0, unbounded); })
        .and_then([&] { return within("parameters.generations", asked.generations, 1.0, 8.0); })
        .and_then([&] { return within("parameters.forking", double{asked.forking}, 0.0, 1.0); })
        .and_then([&] { return within("parameters.most", asked.most, 1.0, double{1U << 22U}); })
        .and_then([&] { return within("tip_count", static_cast<double>(scene.tip_count), 1.0, double{asked.most}); })
        .and_then([&] { return bounded(asked.girth); })
        .transform([&] { return rowed(Colonization{scene}.grow(), asked.girth, 0.0F); });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto simulation_branches_grow(const simulation_branch_scene* scene, field_branch_station* stations, std::size_t capacity, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::simulation::written([&] { return graphics::simulation::grown(*scene); }, stations, capacity, refusal);
}
