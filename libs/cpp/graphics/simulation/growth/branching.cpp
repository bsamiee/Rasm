#include "branching.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <limits>
#include <numbers>
#include <numeric>
#include <optional>
#include <queue>
#include <ranges>
#include <span>
#include <tuple>
#include <unordered_map>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/vectors.h"
#include "graphics/scheduling/limits.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/simulation/domain.h"
#include "graphics/simulation/domain.hxx"

namespace graphics::simulation {

namespace {

using data::outcomes::iterate;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::least_normal;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto most_places = 1U << 24U;
constexpr auto least_gain = 1.0F / 8.0F;
constexpr auto crowded = 0.75F;
constexpr auto unreached = std::numeric_limits<float>::infinity();

// --- [TYPES] ---------------------------------------------------------------------------

// --- [DRAWS]

auto keyed(std::same_as<std::uint32_t> auto... words) -> std::uint32_t {
    return std::ranges::fold_left(std::array{words...}, 0x9E3779B9U, [](std::uint32_t held, std::uint32_t word) static { return shading_mixed_word(held ^ word); });
}

auto drawn(std::same_as<std::uint32_t> auto... words) -> float { return std::ldexp(static_cast<float>(keyed(words...) >> 8U), -24); }

// --- [VECTORS]

auto placed(packed_float3 position) -> simd_float3 { return simd_make_float3(position.x, position.y, position.z); }

auto unit(simd_float3 way) -> simd_float3 {
    const auto length = simd_length(way);
    return length > 0.0F ? way / length : simd_float3{};
}

auto cell_of(std::size_t number, simd_int3 counts) -> simd_int3 {
    const auto across = static_cast<std::size_t>(counts.x);
    const auto sheet = across * static_cast<std::size_t>(counts.y);
    return simd_make_int3(static_cast<std::int32_t>(number % across), static_cast<std::int32_t>(number % sheet / across), static_cast<std::int32_t>(number / sheet));
}

// --- [GROUND]

struct Lattice {
    static constexpr auto axes = std::size(simulation_growth_scene{}.cells);

    simd_float3 side;
    simd_int3 counts;
    simd_int3 repeating;

    auto total() const -> std::size_t { return static_cast<std::size_t>(counts.x) * static_cast<std::size_t>(counts.y) * static_cast<std::size_t>(counts.z); }

    auto cell(simd_float3 place) const -> simd_int3 { return simd_int(__builtin_elementwise_floor(place / side)); }

    auto row(simd_int3 cell) const -> std::optional<std::size_t> {
        const auto at = (repeating & (((cell % counts) + counts) % counts)) | (~repeating & cell);
        const auto lane = [&](std::size_t axis) { return static_cast<std::size_t>(at[axis]); };
        return simd_all((at >= 0) & (at < counts)) ? std::optional{lane(0U) + (static_cast<std::size_t>(counts.x) * (lane(1U) + (static_cast<std::size_t>(counts.y) * lane(2U))))} : std::nullopt;
    }
};

class Ground : public Lattice {
public:
    Ground(const simulation_growth_scene& stated, float step)
        : Lattice{lattice_of(stated, step)},
          origin_{placed(stated.domain.origin)},
          size_{placed(stated.domain.size)},
          period_{-simd_float(repeating) * size_},
          thin_{size_ < step},
          openness_{data::outcomes::borrowed(stated.openness, total())},
          opening_{data::outcomes::borrowed(stated.opening, total())} {}

    auto size() const -> simd_float3 { return size_; }

    auto flat() const -> bool { return simd_any(thin_); }

    auto normal() const -> simd_float3 { return -simd_float(thin_); }

    auto walled() const -> bool { return !openness_.empty(); }

    auto laid(simd_float3 place) const -> simd_float3 { return place * (1.0F - normal()); }

    auto within(packed_float3 place) const -> simd_float3 { return laid(placed(place) - origin_); }

    auto nearest(simd_float3 way) const -> simd_float3 { return way - (period_ * __builtin_elementwise_round(way / size_)); }

    auto middle(simd_int3 cell) const -> simd_float3 { return laid((simd_float(cell) + 0.5F) * side); }

    auto openness(simd_int3 cell) const -> float { return read(openness_, cell, 1.0F, 0.0F); }

    auto openness(simd_float3 place) const -> float { return openness(cell(place)); }

    auto opening(simd_float3 place) const -> float { return read(opening_, cell(place), 0.0F, unreached); }

    auto clear(simd_float3 from, simd_float3 way) const -> bool {
        const auto start = from / side;
        const auto run = way / side;
        const auto first = cell(from);
        const auto crossed = simd_abs(cell(from + way) - first);
        const auto entered = [&](std::size_t axis, std::int32_t crossing) {
            const bool forward = run[axis] > 0.0F;
            const auto border = forward ? first[axis] + 1 + crossing : first[axis] - crossing;
            auto next = simd_int(__builtin_elementwise_floor(start + ((static_cast<float>(border) - start[axis]) / run[axis] * run)));
            next[axis] = forward ? border : border - 1;
            return openness(next) > 0.0F;
        };
        return openness(first) > 0.0F && std::ranges::all_of(std::views::indices(axes), [&](std::size_t axis) {
            return std::ranges::all_of(std::views::indices(+crossed[axis]), [&](std::int32_t crossing) { return entered(axis, crossing); });
        });
    }

private:
    static auto lattice_of(const simulation_growth_scene& stated, float step) -> Lattice {
        const auto size = placed(stated.domain.size);
        const bool celled = stated.openness != nullptr || stated.opening != nullptr;
        const auto count = [&](std::size_t axis) { return celled && size[axis] >= step ? static_cast<std::int32_t>(std::span{stated.cells}[axis]) : 1; };
        const auto repeats = [&](std::size_t axis) { return std::span{stated.domain.lower}[axis] == simulation_side_periodic && size[axis] >= step ? -1 : 0; };
        const auto counts = simd_make_int3(count(0U), count(1U), count(2U));
        return {.side = size / simd_float(counts), .counts = counts, .repeating = simd_make_int3(repeats(0U), repeats(1U), repeats(2U))};
    }

    auto read(std::span<const float> cells, simd_int3 cell, float unstated, float outside) const -> float {
        return row(cell).transform([&](std::size_t at) { return cells.empty() ? unstated : cells[at]; }).value_or(outside);
    }

    simd_float3 origin_;
    simd_float3 size_;
    simd_float3 period_;
    simd_int3 thin_;
    std::span<const float> openness_;
    std::span<const float> opening_;
};

class Buckets : Lattice {
public:
    Buckets(const Ground& ground, float reach)
        : Lattice{lattice_of(ground, reach)}, span_{(repeating & simd_min(counts, simd_make_int3(3, 3, 3))) | (~repeating & (1 - (2 * (counts > 1))))} {}

    auto add(simd_float3 place, std::uint32_t item) -> void {
        std::ranges::for_each(row(held(place)), [&](std::size_t at) { rows_[at].push_back(item); });
    }

    auto near(simd_float3 place) const {
        const auto first = held(place) - (span_ / 2);
        const auto group = [this, first](std::int32_t number) {
            const auto found = row(first + cell_of(static_cast<std::size_t>(number), span_));
            return found.and_then([this](std::size_t at) { return data::outcomes::find(rows_, at); });
        };
        return std::views::indices(span_.x * span_.y * span_.z) | std::views::transform(group) | std::views::join | std::views::join;
    }

private:
    static auto lattice_of(const Ground& ground, float reach) -> Lattice {
        constexpr float most = 1U << (std::numeric_limits<std::size_t>::digits / axes);
        const auto counts = simd_int(simd_clamp(ground.laid(ground.size() / reach), simd_make_float3(1.0F, 1.0F, 1.0F), simd_make_float3(most, most, most)));
        return {.side = ground.size() / simd_float(counts), .counts = counts, .repeating = ground.repeating};
    }

    auto held(simd_float3 place) const -> simd_int3 {
        const auto at = cell(place);
        return (repeating & at) | (~repeating & simd_clamp(at, simd_make_int3(0, 0, 0), counts - 1));
    }

    simd_int3 span_;
    std::unordered_map<std::size_t, std::vector<std::uint32_t>> rows_;
};

// --- [STATIONS]

struct Grown {
    simd_float3 place;
    float distance;
    float arrival;
    std::uint32_t parent{field_none};
    bool struck{};
    bool leader{};
};

struct Stations {
    std::vector<field_branch_station> rows;

    auto write(std::span<std::byte> room) const -> std::size_t {
        const auto bytes = std::as_bytes(std::span{rows});
        std::ranges::copy(bytes.first(bytes.size() <= room.size() ? bytes.size() : 0UZ), room.begin());
        return rows.size();
    }
};

// --- [BRANCHES]

struct Place {
    simd_float3 at;
    float opens;
    float away{unreached};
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
    static constexpr auto fork_draw = 0U;
    static constexpr auto turn_draw = 1U;
    static constexpr auto side_draw = 2U;

public:
    Colonization(const simulation_growth_scene& scene, const simulation_branch_parameters& asked)
        : ground_{scene, asked.step},
          sources_{ground_, asked.reach},
          pieces_{ground_, asked.meeting == simulation_branch_meeting_joined ? std::max(asked.reach, 2.0F * asked.step) : 2.0F * asked.step},
          tips_(std::from_range, data::outcomes::borrowed(scene.tips, scene.tip_count)),
          targets_{data::outcomes::borrowed(scene.targets, scene.target_count)},
          asked_{asked},
          field_{shading_seed_hashed(asked.seed)},
          kept_{asked.persistence > 0.0F ? std::exp(-asked.step / asked.persistence) : 0.0F} {
        std::ranges::stable_sort(tips_, {}, &simulation_growth_tip::time);
    }

    auto grow() -> std::vector<Grown> {
        const auto interval = double{asked_.step} / double{asked_.speed};
        std::ranges::for_each(std::views::indices(asked_.generations) | std::views::take_while([&](std::uint32_t) { return grown_.size() < asked_.most; }), [&](std::uint32_t generation) {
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
    auto sow(std::uint32_t generation) -> void {
        scale_ = std::ldexp(1.0F, static_cast<int>(asked_.generations - 1U - generation));
        const auto spacing = scale_ * asked_.spacing;
        const auto wanted = ground_.laid(ground_.size() / spacing);
        const auto counts = simd_max(simd_int(__builtin_elementwise_ceil(wanted + (0.5F * simd_float(ground_.repeating)))), simd_make_int3(1, 1, 1));
        const auto pitch = spacing + (simd_float(ground_.repeating) * (spacing - (ground_.size() / simd_float(counts))));
        const auto sown = [&](std::int32_t number) {
            const auto cell = cell_of(static_cast<std::size_t>(number), counts);
            const auto key = simd_uint(cell);
            const auto draw = [&](std::uint32_t lane) { return drawn(field_, +key.x, +key.y, +key.z, generation, lane); };
            const auto at = ground_.laid(pitch * (simd_float(cell) + simd_make_float3(draw(0U), draw(1U), draw(2U))));
            return Place{.at = at, .opens = draw(3U) < ground_.openness(at) ? ground_.opening(at) : unreached};
        };
        places_.assign_range(std::views::indices(counts.x * counts.y * counts.z) | std::views::transform(sown));
        places_.append_range(targets_ | std::views::transform([&](packed_float3 target) {
            const auto at = ground_.within(target);
            return Place{.at = at, .opens = ground_.opening(at)};
        }));
        std::erase_if(places_, [](const Place& place) static { return !std::isfinite(place.opens); });
        live_.assign_range(std::views::indices(static_cast<std::uint32_t>(places_.size())));
        sources_ = Buckets{ground_, scale_ * asked_.reach};
        std::ranges::for_each(live_, [&](std::uint32_t place) { sources_.add(places_[place].at, place); });
        std::ranges::for_each(std::views::indices(static_cast<std::uint32_t>(grown_.size())), [&](std::uint32_t number) { feel(number); });
    }

    auto add(Grown station, Shoot shoot) -> void {
        const auto number = static_cast<std::uint32_t>(grown_.size());
        grown_.push_back(station);
        shoots_.push_back(shoot);
        pieces_.add(station.place, number);
        feel(number);
    }

    auto feel(std::uint32_t number) -> void {
        const auto from = grown_[number].place;
        const auto closer = [&](std::uint32_t source) {
            const auto& place = places_[source];
            const auto way = ground_.nearest(place.at - from);
            const auto away = simd_length(way);
            return away < scale_ * asked_.reach && away < place.away && ground_.clear(from, way) ? std::optional{std::pair{source, away}} : std::nullopt;
        };
        std::ranges::for_each(sources_.near(from) | std::views::transform(closer) | std::views::join, [&](const auto& found) {
            const auto [source, away] = found;
            auto& place = places_[source];
            place.nearest = number;
            place.away = away;
        });
    }

    auto lead(simd_float3 heading, std::uint32_t name) -> void {
        const auto room = asked_.most - (tips_.size() - started_);
        const auto clear = [&](std::uint32_t piece) {
            const auto length = std::min(asked_.step, asked_.leader - static_cast<float>(piece) * asked_.step);
            return grown_.size() < room && length > 0.0F && simd_length_squared(heading) > 0.0F && ground_.clear(grown_.back().place, length * heading)
                   && (!ground_.flat() || !crossed(static_cast<std::uint32_t>(grown_.size() - 1U), length * heading));
        };
        std::ranges::for_each(std::views::indices(asked_.most) | std::views::take_while(clear), [&](std::uint32_t piece) {
            const auto parent = static_cast<std::uint32_t>(grown_.size() - 1U);
            const auto& from = grown_[parent];
            const auto distance = std::min(asked_.leader, static_cast<float>(piece + 1U) * asked_.step);
            const auto length = distance - from.distance;
            const auto end = from.place + length * heading;
            const auto arrival = std::max(from.arrival, ground_.opening(end)) + length / asked_.speed;
            ++shoots_[parent].children;
            add({.place = end, .distance = distance, .arrival = arrival, .parent = parent, .leader = true}, {.heading = heading, .name = keyed(name, piece)});
        });
    }

    auto sprout(float now) -> void {
        const auto due = std::ranges::subrange(tips_.begin() + static_cast<std::ptrdiff_t>(started_), std::ranges::upper_bound(tips_, now, {}, &simulation_growth_tip::time));
        std::ranges::for_each(due, [&](const simulation_growth_tip& tip) {
            const auto [across, down, inward] = std::bit_cast<std::array<std::uint32_t, 3>>(tip.position);
            const auto aimed = ground_.laid(placed(tip.heading));
            const auto heading = unit(asked_.leader > 0.0F && simd_length_squared(aimed) <= 0.0F ? ground_.laid(placed(asked_.pull)) : aimed);
            const auto name = keyed(field_, across, down, inward);
            add({.place = ground_.within(tip.position), .distance = 0.0F, .arrival = tip.time}, {.heading = heading, .name = name});
            ++started_;
            lead(heading, name);
        });
    }

    auto turned(simd_float3 heading, std::uint32_t name, float angle) const -> simd_float3 {
        const auto around = math_tau * drawn(name, side_draw);
        const auto normal = ground_.normal();
        const field_branch_bends bends{.facing = {.x = normal.x, .y = normal.y, .z = normal.z}};
        return placed(field_branch_turned(&bends, {.x = heading.x, .y = heading.y, .z = heading.z}, angle, around));
    }

    auto lateral(simd_float3 heading, simd_float3 toward, std::uint32_t name) const -> simd_float3 {
        const auto angle = std::lerp(asked_.angles.x, asked_.angles.y, drawn(name, turn_draw));
        const auto across = toward - simd_dot(heading, toward) * heading;
        const auto bend = [&] { return turned(heading, name, ground_.flat() && drawn(name, side_draw) < 0.5F ? -angle : angle); };
        return simd_length_squared(across) > std::numeric_limits<float>::epsilon() ? std::cos(angle) * heading + std::sin(angle) * unit(across) : bend();
    }

    auto crossed(std::uint32_t number, simd_float3 way) const -> std::optional<float> {
        const auto from = grown_[number].place;
        const auto meet = [&](std::uint32_t piece) {
            const auto parent = grown_[piece].parent;
            const bool other = parent != field_none && parent != number && piece != number;
            const auto met = [&] {
                const auto along = grown_[piece].place - grown_[parent].place;
                const auto start = ground_.nearest(grown_[piece].place - from) - along;
                const auto signed_area = [&](simd_float3 left, simd_float3 right) { return simd_dot(simd_cross(left, right), ground_.normal()); };
                const auto area = signed_area(way, along);
                const auto ours = signed_area(start, along) / area;
                const auto theirs = signed_area(start, way) / area;
                return area != 0.0F && ours > 0.0F && ours <= 1.0F && theirs >= 0.0F && theirs <= 1.0F ? ours : unreached;
            };
            return other ? met() : unreached;
        };
        const auto first = std::ranges::fold_left(pieces_.near(from) | std::views::transform(meet), unreached, std::ranges::min);
        return first <= 1.0F ? std::optional{first} : std::nullopt;
    }

    auto fitted(std::uint32_t number, simd_float3 way, const auto& felt) const -> std::optional<Piece> {
        const auto from = grown_[number].place;
        const bool nears = std::ranges::any_of(felt, [&](const auto& source) {
            const auto before = ground_.nearest(places_[source.second].at - from);
            const auto after = before - way;
            return simd_length(after) <= simd_length(before) - (least_gain * asked_.step) && ground_.clear(from + way, after);
        });
        const auto met = [&] {
            const auto share = ground_.flat() ? crossed(number, way) : std::nullopt;
            const bool ends = share.has_value();
            return !ends || asked_.meeting == simulation_branch_meeting_stopped ? std::optional{Piece{.way = share.value_or(1.0F) * way, .ended = ends}} : std::nullopt;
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
            const auto name = keyed(shoot.name, shoot.children);
            const auto toward = [&](const auto& source) { return ground_.nearest(places_[source.second].at - grown_[number].place); };
            const auto closest = toward(*std::ranges::min_element(felt, {}, [&](const auto& source) { return simd_length(toward(source)); }));
            const auto sought = unit(std::ranges::fold_left(felt, simd_float3{}, [&](simd_float3 held, const auto& source) -> simd_float3 { return held + unit(toward(source)); }));
            const bool starts = grown_[number].parent == field_none;
            const bool free = grown_.size() + (tips_.size() - started_) < asked_.most && !shoot.ended && (starts || shoot.children == 0U || drawn(shoot.name, fork_draw) < asked_.forking);
            const bool turns = starts || shoot.children > 0U || simd_dot(unit(closest), shoot.heading) >= kept_;
            const bool side = shoot.children > 0U && asked_.angles.y > 0.0F && simd_length_squared(shoot.heading) > 0.0F;
            const auto angle = asked_.wander * std::sqrt(asked_.step / std::max(asked_.persistence, asked_.step)) * ((2.0F * drawn(name, turn_draw)) - 1.0F);
            const auto steered = side ? lateral(shoot.heading, sought, name) : turned(unit(((1.0F - kept_) * (sought + ground_.laid(placed(asked_.pull)))) + (kept_ * shoot.heading)), name, angle);
            const auto fitting = [&] {
                return fitted(number, asked_.step * steered, felt).or_else([&] {
                    return turns ? fitted(number, std::min(asked_.step, simd_length(closest)) * (side ? lateral(shoot.heading, closest, name) : unit(closest)), felt) : std::nullopt;
                });
            };
            const auto piece = free ? fitting() : std::nullopt;
            std::ranges::for_each(piece, [&](const Piece& found) {
                const auto& from = grown_[number];
                const auto length = simd_length(found.way);
                const auto opened = std::ranges::min(felt | std::views::transform([&](const auto& source) { return places_[source.second].opens; }));
                ++shoots_[number].children;
                add({.place = from.place + found.way, .distance = from.distance + length, .arrival = std::max(from.arrival, opened) + (length / asked_.speed), .parent = number},
                    {.heading = unit(found.way), .name = name, .ended = found.ended});
            });
        };
        std::ranges::for_each(feelings | std::views::chunk_by([](const auto& first, const auto& second) static { return first.first == second.first; }), grow_station);
    }

    auto next(std::uint64_t tick, double interval, bool went_on) const -> std::optional<std::uint64_t> {
        const auto start = started_ < tips_.size() ? tips_[started_].time : unreached;
        const auto now = static_cast<float>(static_cast<double>(tick) * interval);
        const auto opening = std::ranges::fold_left(
            live_ | std::views::transform([&](std::uint32_t source) { return places_[source].opens; }) | std::views::filter([&](float opens) { return opens > now; }), unreached, std::ranges::min);
        const auto event = went_on ? now : std::min(start, opening);
        const auto coming = std::max(static_cast<double>(tick + 1U), std::ceil(double{event} / interval));
        return std::isfinite(event) && grown_.size() < asked_.most ? std::optional{static_cast<std::uint64_t>(coming)} : std::nullopt;
    }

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
        const auto count = asked_.meeting == simulation_branch_meeting_joined && grown_.size() < asked_.most ? static_cast<std::uint32_t>(grown_.size()) : 0U;
        const auto tip = [&](std::uint32_t number) { return shoots_[number].children == 0U; };
        const auto room = [&](std::uint32_t) { return grown_.size() < asked_.most; };
        std::ranges::for_each(std::views::indices(count) | std::views::filter(tip) | std::views::take_while(room), [&](std::uint32_t number) {
            const auto& from = grown_[number];
            const auto closest = std::ranges::fold_left(pieces_.near(from.place), std::optional<Grown>{}, [&](const std::optional<Grown>& held, std::uint32_t other) {
                const auto way = ground_.nearest(grown_[other].place - from.place);
                const auto length = simd_length(way);
                const bool nearer = length > 0.0F && length < held.transform(&Grown::distance).value_or(asked_.reach) && apart(number, other) && ground_.clear(from.place, way);
                return nearer ? std::optional{Grown{.place = from.place + way, .distance = length, .arrival = std::max(from.arrival + length / asked_.speed, grown_[other].arrival), .parent = number}}
                              : held;
            });
            std::ranges::for_each(closest, [&](Grown station) {
                station.distance += from.distance;
                grown_.push_back(station);
            });
        });
    }

    Ground ground_;
    Buckets sources_;
    Buckets pieces_;
    std::vector<simulation_growth_tip> tips_;
    std::span<const packed_float3> targets_;
    std::vector<Place> places_{};
    std::vector<std::uint32_t> live_{};
    std::vector<Grown> grown_{};
    std::vector<Shoot> shoots_{};
    std::size_t started_{};
    std::uint64_t tick_{};
    simulation_branch_parameters asked_;
    std::uint32_t field_;
    float kept_;
    float scale_{1.0F};
};

// --- [DISCHARGE]

struct Site {
    simd_float3 place;
    std::uint32_t from;
    float crowding;
    float way;
    float openness;
};

class Passage {
    static constexpr std::array axes{simd_int3{1, 0, 0}, simd_int3{0, 1, 0}, simd_int3{0, 0, 1}};

    static auto around(simd_int3 cell) {
        return std::views::indices(27UZ) | std::views::transform([cell](std::size_t number) { return cell + cell_of(number, simd_make_int3(3, 3, 3)) - 1; });
    }

public:
    Passage() = default;

    Passage(const Ground& ground, std::span<const simd_float3> targets)
        : ways_(ground.walled() && !targets.empty() ? ground.total() : 0UZ, unreached) {
        std::vector<bool> settled(ways_.size());
        std::priority_queue<Front, std::vector<Front>, std::greater<>> fronts;
        const auto offer = [&](std::size_t row, float way) {
            const bool shorter = way < ways_[row];
            ways_[row] = shorter ? way : ways_[row];
            std::ranges::for_each(std::views::indices(shorter ? 1 : 0), [&](int) { fronts.push({.way = way, .row = row}); });
        };
        const auto open_row = [&](simd_int3 cell, const auto& visit) {
            const auto row = ground.openness(cell) > 0.0F ? ground.row(cell) : std::nullopt;
            std::ranges::for_each(row, visit);
        };
        const auto settled_way = [&](simd_int3 cell) { return ground.row(cell).transform([&](std::size_t row) { return settled[row] ? ways_[row] : unreached; }).value_or(unreached); };
        const auto solved = [&](simd_int3 cell, float slowness) {
            struct Sum {
                float weight{};
                float first{};
                float second{};
                float way{unreached};
            };
            const auto side = [&](std::size_t axis) { return std::pair{std::min(settled_way(cell - axes[axis]), settled_way(cell + axes[axis])), 1.0F / (ground.side[axis] * ground.side[axis])}; };
            std::array sides{side(0U), side(1U), side(2U)};
            std::ranges::sort(sides);
            return std::ranges::fold_left(sides, Sum{}, [&](const Sum& held, const auto& next_side) {
                const auto [way, weight] = next_side;
                const auto shifted = [&] {
                    const Sum next{.weight = held.weight + weight, .first = held.first + (weight * way), .second = held.second + (weight * way * way)};
                    const auto root = std::max((next.first * next.first) - (next.weight * (next.second - (slowness * slowness))), 0.0F);
                    return Sum{.weight = next.weight, .first = next.first, .second = next.second, .way = (next.first + std::sqrt(root)) / next.weight};
                };
                return way < held.way ? shifted() : held;
            }).way;
        };
        std::ranges::for_each(targets | std::views::take(ways_.empty() ? 0UZ : targets.size()), [&](simd_float3 target) {
            std::ranges::for_each(around(ground.cell(target)), [&](simd_int3 cell) { open_row(cell, [&](std::size_t row) { offer(row, simd_length(ground.middle(cell) - target)); }); });
        });
        const auto march = [&] {
            const auto front = fronts.top();
            fronts.pop();
            const bool first = !settled[front.row];
            settled[front.row] = true;
            const auto cell = cell_of(front.row, ground.counts);
            std::ranges::for_each(std::views::indices(first ? axes.size() * 2U : 0UZ), [&](std::size_t side) {
                const auto next = side % 2U == 0U ? cell + axes[side / 2U] : cell - axes[side / 2U];
                open_row(next, [&](std::size_t row) { offer(row, settled[row] ? unreached : solved(next, 1.0F / ground.openness(next))); });
            });
        };
        std::ranges::for_each(std::views::repeat(0) | std::views::take_while([&](int) { return !fronts.empty(); }), [&](int) { march(); });
    }

    auto stated() const -> bool { return !ways_.empty(); }

    auto operator()(const Ground& ground, simd_float3 place) const -> float {
        return std::ranges::fold_left(around(ground.cell(place)) | std::views::transform([&](simd_int3 cell) {
            return ground.row(cell).transform([&](std::size_t row) { return ways_[row] + simd_length(ground.middle(cell) - place); }).value_or(unreached);
        }),
            unreached,
            std::ranges::min);
    }

private:
    struct Front {
        float way;
        std::size_t row;

        auto operator<=>(const Front&) const = default;
    };

    std::vector<float> ways_{};
};

class Leader {
    static constexpr auto turn_draw = 0U;
    static constexpr auto lift_draw = 1U;
    static constexpr auto pick_draw = 2U;

public:
    Leader(const simulation_growth_scene& scene, const simulation_discharge_parameters& asked)
        : ground_{scene, asked.step}, asked_{asked}, field_{shading_seed_hashed(asked.seed)} {
        targets_.assign_range(data::outcomes::borrowed(scene.targets, scene.target_count) | std::views::transform([&](packed_float3 target) { return ground_.within(target); }));
        passage_ = Passage{ground_, targets_};
        wanted_ = std::min<std::size_t>(asked_.strikes, targets_.size());
        std::ranges::for_each(data::outcomes::borrowed(scene.tips, scene.tip_count),
            [&](const simulation_growth_tip& tip) { add({.place = ground_.within(tip.position), .distance = 0.0F, .arrival = tip.time}, unit(ground_.laid(placed(tip.heading)))); });
    }

    auto grow() -> std::vector<Grown> {
        const auto goes_on = [&](int) { return !sites_.empty() && grown_.size() < asked_.most && (wanted_ == 0U || struck_ < wanted_); };
        std::ranges::for_each(std::views::repeat(0) | std::views::take_while(goes_on), [&](int) { extend(); });
        return std::move(grown_);
    }

private:
    auto screening(float steps) const -> float { return ground_.flat() ? std::log(steps) : -1.0F / steps; }

    auto way(simd_float3 place) const -> float {
        const auto straight = [&] {
            return std::ranges::fold_left(targets_ | std::views::transform([&](simd_float3 target) { return simd_length(ground_.nearest(target - place)); }), unreached, std::ranges::min);
        };
        return targets_.empty() ? 0.0F : passage_.stated() ? passage_(ground_, place) : straight();
    }

    auto level(const Site& site) const -> float { return site.crowding - (asked_.pull * site.way / asked_.step); }

    auto direction(std::uint32_t number, std::uint32_t index) const -> simd_float3 {
        const auto turn = drawn(field_, number, turn_draw);
        const auto lift = drawn(field_, number, lift_draw);
        const auto count = static_cast<float>(directions());
        const auto place = static_cast<float>(index);
        const auto height = ground_.flat() ? 0.0F : 1.0F - (2.0F * (place + lift) / count);
        const auto angle = math_tau * (ground_.flat() ? (place + turn) / count : (place / std::numbers::phi_v<float>)+turn);
        const auto across = std::sqrt(std::max(1.0F - (height * height), 0.0F));
        const auto direction = simd_make_float3(across * std::cos(angle), across * std::sin(angle), height);
        const auto normal = ground_.normal();
        return normal.x != 0.0F ? direction.zxy : normal.y != 0.0F ? direction.yzx : direction;
    }

    auto directions() const -> std::uint32_t { return ground_.flat() ? 6U : 16U; }

    auto steps(simd_float3 from, simd_float3 to) const -> float { return simd_length(ground_.nearest(to - from)) / asked_.step; }

    auto add(Grown station, simd_float3 heading) -> void {
        const auto number = static_cast<std::uint32_t>(grown_.size());
        grown_.push_back(station);
        std::erase_if(sites_, [&](const Site& site) { return steps(station.place, site.place) < crowded; });
        std::ranges::for_each(sites_, [&](Site& site) { site.crowding += screening(steps(station.place, site.place)); });
        const auto candidate = [&](std::uint32_t index) -> std::optional<Site> {
            const auto along = direction(number, index);
            const auto place = station.place + (asked_.step * along);
            const auto apart = [&](const Grown& other) { return steps(other.place, place) >= crowded; };
            const bool free = (simd_length_squared(heading) == 0.0F || simd_dot(along, heading) > 0.0F) && ground_.clear(station.place, asked_.step * along) && std::ranges::all_of(grown_, apart);
            const auto distance = free ? way(place) : unreached;
            const auto crowding = [&] { return std::ranges::fold_left(grown_ | std::views::transform([&](const Grown& other) { return screening(steps(other.place, place)); }), 0.0F, std::plus{}); };
            return std::isfinite(distance) ? std::optional{Site{.place = place, .from = number, .crowding = crowding(), .way = distance, .openness = ground_.openness(place)}} : std::nullopt;
        };
        sites_.append_range(std::views::indices(directions()) | std::views::transform(candidate) | std::views::join);
    }

    auto picked() const -> std::size_t {
        const auto [least, most] = std::ranges::minmax(sites_ | std::views::transform([&](const Site& site) { return level(site); }));
        const auto span = std::max(most - least, std::numeric_limits<float>::min());
        std::vector<double> sums(sites_.size());
        std::transform_inclusive_scan(
            sites_.begin(),
            sites_.end(),
            sums.begin(),
            std::plus{},
            [&](const Site& site) { return double{site.openness} * std::pow(double{(level(site) - least) / span}, double{asked_.exponent}); },
            0.0);
        const auto rank = double{drawn(field_, static_cast<std::uint32_t>(grown_.size()), pick_draw)} * sums.back();
        const auto found = std::ranges::upper_bound(sums, rank);
        return std::min(static_cast<std::size_t>(std::ranges::distance(sums.begin(), found)), sites_.size() - 1U);
    }

    auto extend() -> void {
        const auto site = sites_[picked()];
        const auto from = grown_[site.from];
        const auto arrived = [&](float length) { return from.arrival + (length / asked_.speed); };
        const Grown station{.place = site.place, .distance = from.distance + asked_.step, .arrival = arrived(asked_.step), .parent = site.from};
        const auto number = static_cast<std::uint32_t>(grown_.size());
        add(station, {});
        const auto struck = [&](simd_float3 target) {
            const auto left = ground_.nearest(target - station.place);
            return simd_length(left) <= asked_.step && ground_.clear(station.place, left);
        };
        const auto met = grown_.size() < asked_.most ? std::ranges::find_if(targets_, struck) : targets_.end();
        std::ranges::for_each(std::views::repeat(met, met != targets_.end() ? 1 : 0), [&](auto target) {
            const auto left = ground_.nearest(*target - station.place);
            const auto length = simd_length(left);
            grown_.push_back({.place = station.place + left, .distance = station.distance + length, .arrival = station.arrival + (length / asked_.speed), .parent = number, .struck = true});
            targets_.erase(target);
            ++struck_;
            passage_ = struck_ < wanted_ ? Passage{ground_, targets_} : Passage{};
            std::ranges::for_each(sites_, [&](Site& held) { held.way = way(held.place); });
            std::erase_if(sites_, [](const Site& held) static { return !std::isfinite(held.way); });
        });
    }

    Ground ground_;
    std::vector<simd_float3> targets_{};
    Passage passage_{};
    std::vector<Grown> grown_{};
    std::vector<Site> sites_{};
    std::size_t wanted_{};
    std::size_t struck_{};
    simulation_discharge_parameters asked_;
    std::uint32_t field_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PATHS]

auto rowed(std::span<const Grown> grown, const simulation_growth_scene& scene, const field_branch_girth& girth, float least) -> Stations {
    const auto nodes = std::views::indices(static_cast<std::uint32_t>(grown.size()));
    const auto starts = [&](std::uint32_t node) { return grown[node].parent == field_none; };

    std::vector<float> reach(std::from_range, grown | std::views::transform(&Grown::distance));
    std::vector<bool> struck(std::from_range, grown | std::views::transform(&Grown::struck));
    std::vector<std::uint32_t> next(grown.size(), field_none);
    const auto leading = [&](std::uint32_t node) { return std::tuple{bool{struck[node]}, grown[node].leader, reach[node]}; };
    std::ranges::for_each(nodes | std::views::reverse | std::views::filter(std::not_fn(starts)), [&](std::uint32_t node) {
        const auto parent = grown[node].parent;
        next[parent] = next[parent] == field_none || leading(node) >= leading(next[parent]) ? node : next[parent];
        reach[parent] = std::max(reach[parent], reach[node]);
        struck[parent] = struck[parent] || struck[node];
    });
    const auto follows = [&](std::uint32_t node) { return !starts(node) && next[grown[node].parent] == node; };

    std::vector<std::uint32_t> order(grown.size(), field_none);
    std::ranges::for_each(nodes, [&](std::uint32_t node) {
        const auto parent = grown[node].parent;
        const bool kept = starts(node) || (order[parent] != field_none && (follows(node) || struck[node] || reach[node] - grown[parent].distance >= least));
        order[node] = !kept ? +field_none : starts(node) || struck[node] ? 0U : order[parent] + (follows(node) ? 0U : 1U);
    });

    auto heads = nodes | std::views::filter([&](std::uint32_t node) { return order[node] != field_none && !follows(node); }) | std::ranges::to<std::vector>();
    std::ranges::sort(heads, {}, [&](std::uint32_t head) { return std::tuple{order[head], grown[head].arrival, head}; });
    Stations stations{};
    stations.rows.reserve(grown.size());
    std::vector<std::uint32_t> numbers(grown.size());
    const auto write = [&](std::uint32_t node) {
        const auto& held = grown[node];
        const auto place = held.place + placed(scene.domain.origin);
        stations.rows.push_back(
            {.position = {.x = place.x, .y = place.y, .z = place.z}, .distance = held.distance, .arrival = held.arrival, .parent = starts(node) ? 0U : numbers[held.parent], .order = order[node]});
        numbers[node] = static_cast<std::uint32_t>(stations.rows.size());
        return next[node];
    };
    std::ranges::for_each(heads, [&](std::uint32_t head) { data::outcomes::walk(head, [&](std::uint32_t node) { return node == field_none ? std::nullopt : std::optional{write(node)}; }); });
    stations.rows.resize(field_branches_trim(stations.rows.data(), stations.rows.size(), unreached, &girth, stations.rows.data(), stations.rows.size()));
    return stations;
}

// --- [GROWTH]

auto sound(const simulation_growth_scene& scene, const auto& asked, std::uint32_t most) -> std::expected<void, scheduling_refusal> {
    const bool celled = scene.openness != nullptr || scene.opening != nullptr;
    const auto& girth = asked.girth;
    return every(within("parameters.step", asked.step, least_normal, greatest_finite),
        within("parameters.speed", asked.speed, least_normal, greatest_finite),
        within("parameters.most", asked.most, 1.0, most),
        within("tip_count", scene.tip_count, 1.0, asked.most),
        within("parameters.girth.tip", girth.tip, 0.0, greatest_finite),
        within("parameters.girth.widest", girth.widest, girth.tip, greatest_finite),
        within("parameters.girth.power", girth.power, 1.0, 8.0),
        within("parameters.girth.thickening", girth.thickening, 0.0, 1.0))
        .and_then([&] { return bounded(scene.domain); })
        .and_then([&] {
            const auto sizes = dimensions(scene.domain);
            const auto shortest = std::ranges::min_element(sizes) - sizes.begin();
            return scheduling::each_row(std::views::zip(sizes, scene.cells), [&](const auto& axis, std::uint32_t row) {
                const auto& [size, cells] = axis;
                return every(within("domain.size", size, row == static_cast<std::uint32_t>(shortest) + 1U ? least_normal : double{asked.step}, greatest_finite, row),
                    within("cells", celled ? cells : 1U, 1U, 1U << 14U, row));
            });
        });
}

auto grown(const simulation_growth_scene& scene, const simulation_branch_parameters& asked) -> std::expected<Stations, scheduling_refusal> {
    const auto& size = scene.domain.size;
    const auto shortest = std::ranges::min(dimensions(scene.domain));
    const auto share = double{size.x} * double{size.y} * double{size.z} / most_places;
    return sound(scene, asked, 1U << 22U)
        .and_then([&] {
            return every(within("parameters.spacing", asked.spacing, shortest < asked.step ? std::sqrt(share / double{shortest}) : std::cbrt(share), greatest_finite),
                within("parameters.clearance", asked.clearance, asked.step / 2.0F, greatest_finite),
                within("parameters.reach", asked.reach, asked.clearance, greatest_finite),
                within("parameters.persistence", asked.persistence, 0.0, greatest_finite),
                within("parameters.leader", asked.leader, 0.0, greatest_finite),
                within("parameters.angles", asked.angles.x, 0.0, std::numbers::pi_v<float>, 1U),
                within("parameters.angles", asked.angles.y, asked.angles.x, std::numbers::pi_v<float>, 2U),
                within("parameters.generations", asked.generations, 1.0, 8.0),
                within("parameters.forking", asked.forking, 0.0, 1.0));
        })
        .transform([&] { return rowed(Colonization{scene, asked}.grow(), scene, asked.girth, 0.0F); });
}

auto grown(const simulation_growth_scene& scene, const simulation_discharge_parameters& asked) -> std::expected<Stations, scheduling_refusal> {
    return sound(scene, asked, 1U << 18U)
        .and_then([&] {
            return every(within("parameters.exponent", asked.exponent, 0.0, 16.0),
                within("parameters.pull", asked.pull, 0.0, 64.0),
                within("parameters.least", asked.least, 0.0, greatest_finite),
                within("parameters.strikes", asked.strikes, 1.0, 1U << 16U));
        })
        .transform([&] { return rowed(Leader{scene, asked}.grow(), scene, asked.girth, asked.least); });
}

}

extern "C" auto simulation_branches_grow(
    const simulation_growth_scene* scene, const simulation_branch_parameters* parameters, field_branch_station* stations, std::size_t capacity, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return grown(*scene, *parameters); }, stations, capacity * sizeof(field_branch_station), refusal);
}

extern "C" auto simulation_discharge_grow(
    const simulation_growth_scene* scene, const simulation_discharge_parameters* parameters, field_branch_station* stations, std::size_t capacity, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return scheduling::stated([&] { return grown(*scene, *parameters); }, stations, capacity * sizeof(field_branch_station), refusal);
}

}
