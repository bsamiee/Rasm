#include "formings.hpp"

#include <algorithm>
#include <array>
#include <compare>
#include <iterator>
#include <map>
#include <optional>
#include <ranges>
#include <set>
#include <tuple>
#include <utility>

namespace graphics::materials {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Placed {
    std::size_t surface{};
    std::size_t place{};
    std::size_t span{};

    auto operator<=>(const Placed&) const = default;
};

struct Found_break {
    std::size_t place{};
    std::size_t taken{};
    std::size_t found{};
};

struct Shown {
    Placed at{};
    std::size_t reader{};

    auto operator<=>(const Shown&) const = default;
};

struct Formed_chain {
    bool settled{};
    bool levels{};
    std::map<Placed, std::size_t> states{};
    std::map<Placed, Forming_step> steps{};
    std::set<Placed> shown{};
};

class Planner {
public:
    Planner(std::span<const Stage_inputs> stages [[clang::lifetimebound]], std::size_t surface)
        : stages_{stages}, end_{.surface = surface} {}

    auto planned() -> Forming_plan {
        locate();
        Formed_chain chain{.settled = true, .levels = loses_below(end_)};
        form_to(chain, {end_});
        show(chain, end_);
        plan_.end = state_of(chain.states, end_);
        assign_slots();
        return std::move(plan_);
    }

private:
    auto stage_at(Placed at) const -> const Stage_inputs& { return stages_[at.surface - 1U]; }

    auto loses_below(Placed at) const -> bool {
        return std::ranges::any_of(stages_.first(at.surface > 0U ? at.surface - 1U : 0U), [](const Stage_inputs& stage) static { return stage.loss != material_loss_none; }) || touched_[at.surface];
    }

    auto ground_of(Placed at, bool settled) const -> Placed {
        const auto& stage = stage_at(at);
        return {.surface = stage.before, .place = settled && stage.loss == material_loss_broken ? breaks_.at(at).place : at.place, .span = at.span};
    }

    auto inputs_of(Placed at, bool settled) const -> std::vector<Placed> {
        const auto& stage = stage_at(at);
        std::vector<Placed> inputs{ground_of(at, settled)};
        inputs.insert(inputs.end(), stage.second != 0U ? 1U : 0U, Placed{.surface = stage.second, .place = at.place, .span = at.span});
        inputs.append_range(stage.named | std::views::transform([&](std::size_t surface) { return Placed{.surface = surface, .place = at.place, .span = at.span}; }));
        return inputs;
    }

    // --- [STATES]

    auto state_of(std::map<Placed, std::size_t>& states, Placed at) -> std::size_t {
        const auto held = states.find(at);
        const auto begun = [&] {
            const auto after = ++values_;
            plan_.steps.push_back({.work = Forming_work::start, .after = after, .span = at.span, .place = at.place, .stands = at.place});
            return states.emplace(at, after).first->second;
        };
        return held != states.end() ? held->second : begun();
    }

    auto named(Formed_chain& chain, Placed at) -> std::vector<std::size_t> {
        return stage_at(at).named
               | std::views::transform([&](std::size_t surface) { return state_of(chain.states, {.surface = surface, .place = at.place, .span = at.span}); })
               | std::ranges::to<std::vector>();
    }

    auto lost(Formed_chain& chain, Placed at) -> std::size_t {
        const auto before = state_of(chain.states, ground_of(at, false));
        auto read = named(chain, at);
        const auto taken = ++plan_.losses;
        const auto moved = stage_at(at).loss == material_loss_broken ? ++plan_.places : 0U;
        plan_.steps.push_back(
            {.work = Forming_work::loss, .node = at.surface - 1U, .before = before, .named = std::move(read), .span = at.span, .place = at.place, .stands = at.place, .moved = moved, .taken = taken});
        return taken;
    }

    // --- [FORMING]

    auto form_to(Formed_chain& chain, const std::vector<Placed>& ends) -> void {
        std::set<Placed> needed{};
        const auto visit = [&](this const auto& self, Placed at) -> void {
            const bool fresh = at.surface > 0U && needed.insert(at).second;
            std::ranges::for_each(fresh ? inputs_of(at, chain.settled) : std::vector<Placed>{}, self);
        };
        std::ranges::for_each(ends, visit);
        std::ranges::for_each(needed | std::views::filter([&](Placed at) { return !chain.states.contains(at); }), [&](Placed at) { form(chain, at); });
    }

    auto form(Formed_chain& chain, Placed at) -> void {
        const auto& stage = stage_at(at);
        const auto ground = ground_of(at, chain.settled);
        const auto known = chain.settled && stage.loss == material_loss_broken ? std::optional{breaks_.at(at)} : std::nullopt;
        std::ranges::for_each(stage.meets && !known ? std::optional{ground} : std::nullopt, [&](Placed met) { show(chain, met); });
        const auto level = stage.span != 0U && at.span == 0U && ground.surface != 0U ? evened({.surface = ground.surface, .place = ground.place, .span = stage.span}) : 0U;
        const auto before = state_of(chain.states, ground);
        const auto taken = known ? known->taken : stage.loss != material_loss_none ? lost(chain, at) : 0U;
        Forming_step step{
            .work = Forming_work::stage,
            .node = at.surface - 1U,
            .before = before,
            .second = stage.second != 0U ? state_of(chain.states, {.surface = stage.second, .place = at.place, .span = at.span}) : 0U,
            .found = known                                ? known->found
                     : stage.loss == material_loss_broken ? before
                                                          : 0U,
            .level = level,
            .named = named(chain, at),
            .span = at.span,
            .place = ground.place,
            .stands = at.place,
            .kept = chain.levels ? ++plan_.depths : 0U,
            .taken = taken
        };
        step.after = ++values_;
        plan_.steps.push_back(step);
        chain.states.emplace(at, step.after);
        chain.steps.emplace(at, std::move(step));
    }

    auto evened(Placed ground) -> std::size_t {
        auto& chain = evened_[{ground.place, ground.span}];
        form_to(chain, {ground});
        return state_of(chain.states, ground);
    }

    auto locate() -> void {
        std::set<Placed> seen{};
        const auto visit = [&](this const auto& self, Placed at) -> void {
            const bool fresh = at.surface > 0U && seen.insert(at).second;
            std::ranges::for_each(fresh && stage_at(at).loss == material_loss_broken ? std::optional{at} : std::nullopt, [this](Placed broken) { find(broken); });
            std::ranges::for_each(fresh ? inputs_of(at, true) : std::vector<Placed>{}, self);
        };
        visit(end_);
    }

    auto find(Placed at) -> void {
        const auto ground = ground_of(at, false);
        Formed_chain chain{.levels = loses_below(at)};
        form_to(chain, inputs_of(at, false));
        show(chain, ground);
        const auto taken = lost(chain, at);
        breaks_.emplace(at, Found_break{.place = plan_.places, .taken = taken, .found = chain.states.at(ground)});
    }

    // --- [SHOWING]

    auto show(Formed_chain& chain, Placed end) -> void {
        std::map<Shown, std::size_t> rows{};
        std::vector<Material_reading> readings{};
        const auto read = [&](this const auto& self, Placed at, Material_reading reading, bool later, bool fresh) -> void {
            const bool held = chain.shown.contains(at);
            const auto row = readings.size() + 1U;
            const bool opens =
                chain.levels && at.surface > 0U && (later || (touched_[at.surface] && !held)) && rows.try_emplace(Shown{.at = at, .reader = later ? std::size_t{reading.reader} : 0U}, row).second;
            std::ranges::for_each(opens ? std::optional{at} : std::nullopt, [&](Placed) {
                const auto& stage = stage_at(at);
                const auto& level = chain.steps.at(at);
                const bool loses = stage.loss != material_loss_none;
                const auto reader = static_cast<std::uint32_t>(row);
                reading.top = static_cast<std::uint32_t>(level.kept - 1U);
                readings.push_back(reading);
                self(ground_of(at, chain.settled),
                    {.reader = reader, .loss = static_cast<std::uint32_t>(level.taken), .flags = loses && fresh && !held ? std::uint32_t{material_reading_fresh} : 0U},
                    later || loses,
                    fresh && !held);
                self({.surface = stage.second, .place = at.place, .span = at.span}, {.reader = reader, .flags = material_reading_second}, later, fresh && !held);
            });
        };
        read(end, {}, false, true);
        const bool changes = chain.levels && std::ranges::any_of(readings, [](const Material_reading& reading) static { return (reading.flags & material_reading_fresh) != 0U; });
        std::ranges::for_each(changes ? std::optional{end} : std::nullopt, [&](Placed) {
            plan_.steps.push_back({.work = Forming_work::depths, .first = plan_.readings.size(), .count = readings.size()});
            plan_.rows = std::max(plan_.rows, readings.size());
            plan_.readings.append_range(readings);
            form_again(chain, end, rows);
            chain.shown.insert(end);
        });
    }

    auto form_again(Formed_chain& chain, Placed end, const std::map<Shown, std::size_t>& rows) -> void {
        std::map<Placed, std::size_t> starts{};
        std::map<Shown, std::size_t> states{};
        std::ranges::for_each(rows, [&](const auto& entry) {
            const auto& [key, row] = entry;
            const bool later = key.reader != 0U;
            const bool ends = key == Shown{.at = end};
            const auto ground = ground_of(key.at, chain.settled);
            const auto state = [&](Placed input, bool lowered) {
                const auto held = states.find({.at = input, .reader = lowered ? row : 0U});
                return input.surface == 0U ? state_of(starts, input) : held != states.end() ? held->second : chain.states.at(input);
            };
            auto step = chain.steps.at(key.at);
            step.before = state(ground, later || stage_at(key.at).loss != material_loss_none);
            step.second = step.second != 0U ? state({.surface = stage_at(key.at).second, .place = key.at.place, .span = key.at.span}, later) : 0U;
            step.after = ends ? chain.states.at(end) : ++values_;
            step.top = std::exchange(step.kept, ends ? step.kept : 0U);
            step.base = ground.surface != 0U ? chain.steps.at(ground).kept : 0U;
            step.worn = row;
            states.emplace(key, step.after);
            plan_.steps.push_back(std::move(step));
        });
    }

    // --- [SLOTS]

    auto assign_slots() -> void {
        const auto numbered = std::views::enumerate(plan_.steps);
        plan_.last.assign(values_ + 1U, 0U);
        std::ranges::for_each(numbered, [&](const auto& entry) {
            const auto& [index, step] = entry;
            const auto use = [&, at = static_cast<std::size_t>(index)](std::size_t value) { plan_.last[value] = at; };
            std::ranges::for_each(std::array{step.before, step.second, step.found, step.level, step.after}, use);
            std::ranges::for_each(step.named, use);
        });
        plan_.last[plan_.end] = plan_.steps.size();
        plan_.slots.assign(values_ + 1U, 0U);
        std::vector<bool> placed(values_ + 1U);
        std::vector<std::size_t> ends{};
        const auto opens = [&](const auto& entry) {
            const auto after = std::get<1>(entry).after;
            return after != 0U && !placed[after];
        };
        std::ranges::for_each(numbered | std::views::filter(opens), [&](const auto& entry) {
            const auto& [index, step] = entry;
            const auto at = static_cast<std::size_t>(index);
            const bool replaces = step.work == Forming_work::stage && step.before != step.second && step.before != step.found && plan_.last[step.before] == at;
            const auto free = replaces ? std::ranges::next(ends.begin(), static_cast<std::ptrdiff_t>(plan_.slots[step.before])) : std::ranges::find_if(ends, [=](std::size_t end) { return end < at; });
            plan_.slots[step.after] = static_cast<std::size_t>(free - ends.begin());
            auto& slot = free != ends.end() ? *free : ends.emplace_back();
            slot = plan_.last[step.after];
            placed[step.after] = true;
        });
        plan_.states = ends.size();
    }

    std::span<const Stage_inputs> stages_;
    Placed end_;
    std::vector<bool> touched_{std::ranges::fold_left(stages_, std::vector<bool>{false}, [](std::vector<bool> held, const Stage_inputs& stage) static {
        held.push_back(stage.loss != material_loss_none || held[stage.before] || held[stage.second]);
        return held;
    })};
    Forming_plan plan_{};
    std::size_t values_{};
    std::map<Placed, Found_break> breaks_{};
    std::map<std::pair<std::size_t, std::size_t>, Formed_chain> evened_{};
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto Forming_plan::before(std::size_t node) const -> std::size_t {
    const auto reaches = [=](const Forming_step& step) { return (step.work == Forming_work::loss || step.work == Forming_work::stage) && step.node >= node; };
    return static_cast<std::size_t>(std::ranges::find_if(steps, reaches) - steps.begin());
}

auto Forming_plan::live_at(std::size_t step) const -> std::vector<std::size_t> {
    auto held = steps | std::views::take(step) | std::views::transform(&Forming_step::after) | std::views::filter([&](std::size_t value) {
        return value != 0U && last[value] >= step;
    }) | std::ranges::to<std::vector>();
    std::ranges::sort(held);
    held.erase(std::ranges::unique(held).begin(), held.end());
    return held;
}

auto Forming_plan::nodes() const -> std::vector<std::size_t> {
    auto held = steps
                | std::views::filter([](const Forming_step& step) static { return step.work == Forming_work::loss || step.work == Forming_work::stage; })
                | std::views::transform(&Forming_step::node)
                | std::ranges::to<std::vector>();
    std::ranges::sort(held);
    held.erase(std::ranges::unique(held).begin(), held.end());
    return held;
}

auto Forming_plan::shows_once() const -> bool { return places == 0U && std::ranges::count(steps, Forming_work::depths, &Forming_step::work) == 1; }

auto plan_formings(std::span<const Stage_inputs> stages, std::size_t surface) -> Forming_plan { return Planner{stages, surface}.planned(); }

}
