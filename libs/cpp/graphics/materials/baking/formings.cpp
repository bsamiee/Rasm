#include "formings.hxx"

#include <algorithm>
#include <compare>
#include <cstddef>
#include <cstdint>
#include <iterator>
#include <map>
#include <optional>
#include <ranges>
#include <set>
#include <span>
#include <utility>
#include <vector>

#include "graphics/materials/loss.h"

namespace graphics::materials {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Placed {
    std::size_t surface{};
    std::size_t place{};
    float spanned{};

    auto operator<=>(const Placed&) const = default;
};

struct Found_break {
    std::size_t place{};
    std::size_t taken{};
    std::size_t found{};
};

struct Exposed {
    Placed at{};
    std::size_t before{};
    std::size_t second{};
};

struct Exposure {
    std::vector<Exposed> rows;
    std::size_t root;
};

struct Formed_chain {
    bool settled{};
    bool shows{};
    std::map<Placed, std::size_t> states{};
    std::map<Placed, Forming_step> steps{};
    std::set<Placed> shown{};
};

class Planner {
public:
    Planner(std::span<const Stage_inputs> stages [[clang::lifetimebound]], std::size_t surface)
        : stages_{stages}, end_{surface} {}

    auto planned() -> Forming_plan {
        Formed_chain chain{.settled = true, .shows = shows(end_, 0.0F)};
        plan_.end = formed(chain, {.surface = end_});
        plan_.shown = shown_alone();
        assign_slots();
        return std::move(plan_);
    }

private:
    auto stage_at(Placed at) const -> const Stage_inputs& { return stages_[at.surface - 1U]; }

    auto shows(std::size_t surfaces, float spanned) const -> bool {
        const auto joins = [=](const Stage_inputs& stage) { return stage.second && std::is_eq(stage.spanned <=> spanned); };
        return std::ranges::any_of(stages_.first(surfaces), [](const Stage_inputs& stage) static { return stage.loss != material_loss_none; })
               && (spanned <= 0.0F || std::ranges::any_of(stages_, joins));
    }

    static auto beside(Placed at, std::size_t surface) -> Placed { return {.surface = surface, .place = at.place, .spanned = at.spanned}; }

    auto second_of(Placed at) const -> std::optional<Placed> {
        return stage_at(at).second.transform([=](std::size_t surface) { return beside(at, surface); });
    }

    auto broken(const Formed_chain& chain, Placed at) -> std::optional<Found_break> { return chain.settled && stage_at(at).loss == material_loss_broken ? std::optional{break_at(at)} : std::nullopt; }

    auto ground_of(const Formed_chain& chain, Placed at) -> Placed {
        const auto moved = broken(chain, at);
        return {.surface = stage_at(at).before, .place = moved ? moved->place : at.place, .spanned = at.spanned};
    }

    auto inputs_of(const Formed_chain& chain, Placed at) -> std::vector<Placed> {
        const auto& stage = stage_at(at);
        std::vector<Placed> inputs{ground_of(chain, at)};
        inputs.append_range(std::views::concat(stage.second, stage.named) | std::views::transform([=](std::size_t surface) { return beside(at, surface); }));
        return inputs;
    }

    // --- [STATES]

    auto state_of(std::map<Placed, std::size_t>& states, Placed at) -> std::size_t {
        const auto begun = [&] {
            plan_.steps.push_back({.after = ++values_, .spanned = at.spanned, .work = Forming_work::start, .place = at.place});
            return states.emplace(at, values_).first;
        };
        const auto held = states.find(at);
        return (held != states.end() ? held : begun())->second;
    }

    auto named(Formed_chain& chain, Placed at) -> std::vector<std::size_t> {
        return stage_at(at).named | std::views::transform([&](std::size_t surface) { return state_of(chain.states, beside(at, surface)); }) | std::ranges::to<std::vector>();
    }

    auto lost(Formed_chain& chain, Placed at) -> std::size_t {
        const auto& stage = stage_at(at);
        plan_.steps.push_back(
            {.node = at.surface - 1U,
                .before = state_of(chain.states, beside(at, stage.before)),
                .named = named(chain, at),
                .spanned = at.spanned,
                .work = Forming_work::loss,
                .place = at.place,
                .moved = stage.loss == material_loss_broken ? ++plan_.places : 0U,
                .taken = ++plan_.losses});
        return plan_.losses;
    }

    // --- [FORMING]

    auto formed(Formed_chain& chain, Placed at) -> std::size_t {
        form_to(chain, {at});
        show(chain, at);
        return state_of(chain.states, at);
    }

    auto form_to(Formed_chain& chain, const std::vector<Placed>& ends) -> void {
        std::set<Placed> needed{};
        const auto visit = [&](this const auto& self, Placed at) -> void {
            const bool fresh = at.surface > 0U && needed.insert(at).second;
            std::ranges::for_each(std::views::indices(fresh ? 1 : 0), [&](int) { std::ranges::for_each(inputs_of(chain, at), self); });
        };
        std::ranges::for_each(ends, visit);
        std::ranges::for_each(needed | std::views::filter([&](Placed at) { return !chain.states.contains(at); }), [&](Placed at) { form(chain, at); });
    }

    auto form(Formed_chain& chain, Placed at) -> void {
        const auto& stage = stage_at(at);
        const auto known = broken(chain, at);
        const auto ground = ground_of(chain, at);
        const auto second = second_of(at);
        show_inputs(chain, at);
        const auto level = [&](Placed input) { return stage.spanned > 0.0F && at.spanned <= 0.0F && input.surface != 0U ? evened(input, stage.spanned) : 0U; };
        Forming_step step{
            .node = at.surface - 1U,
            .before = state_of(chain.states, ground),
            .second = second.transform([&](Placed input) { return state_of(chain.states, input); }).value_or(0U),
            .level = level(ground),
            .second_level = second.transform(level).value_or(0U),
            .named = named(chain, at),
            .spanned = at.spanned,
            .work = Forming_work::stage,
            .place = at.place,
            .kept = chain.shows ? ++plan_.depths : 0U,
            .taken = known                              ? known->taken
                     : stage.loss != material_loss_none ? lost(chain, at)
                                                        : 0U
        };
        step.found = known ? known->found : stage.loss == material_loss_broken ? step.before : 0U;
        step.after = ++values_;
        plan_.steps.push_back(step);
        chain.states.emplace(at, step.after);
        chain.steps.emplace(at, std::move(step));
    }

    auto evened(Placed ground, float spanned) -> std::size_t {
        auto& chain = evened_.try_emplace(Placed{.place = ground.place, .spanned = spanned}, Formed_chain{.settled = true, .shows = shows(end_, spanned)}).first->second;
        return formed(chain, {.surface = ground.surface, .place = ground.place, .spanned = spanned});
    }

    auto break_at(Placed at) -> Found_break {
        const auto find = [&] {
            Formed_chain chain{.shows = shows(at.surface - 1U, at.spanned)};
            form_to(chain, inputs_of(chain, at));
            show_inputs(chain, at);
            const auto taken = lost(chain, at);
            return breaks_.emplace(at, Found_break{.place = plan_.places, .taken = taken, .found = state_of(chain.states, ground_of(chain, at))}).first;
        };
        const auto held = breaks_.find(at);
        return (held != breaks_.end() ? held : find())->second;
    }

    // --- [SHOWING]

    auto show_inputs(Formed_chain& chain, Placed at) -> void {
        const bool meets = stage_at(at).meets && !broken(chain, at);
        std::ranges::for_each(inputs_of(chain, at) | std::views::drop(meets ? 0 : 1), [&](Placed input) { show(chain, input); });
    }

    auto show(Formed_chain& chain, Placed end) -> void {
        const bool unseen = chain.shows && end.surface != 0U && stage_at(end).loss != material_loss_none && chain.shown.insert(end).second;
        std::ranges::for_each(std::views::indices(unseen ? 1 : 0), [&](int) { form_again(chain, end, rows_under(chain, end)); });
    }

    auto rows_under(Formed_chain& chain, Placed end) -> Exposure {
        std::vector<Exposed> rows{};
        const auto read = [&](this const auto& self, Placed at, material_loss_reading reading, bool fresh) -> std::size_t {
            const auto opened = [&] {
                const auto& step = chain.steps[at];
                const auto ground = ground_of(chain, at);
                const auto second = second_of(at).value_or(Placed{});
                const auto unseen = [&](Placed input) { return fresh && !chain.shown.contains(input); };
                rows.push_back({.at = at});
                const auto row = rows.size();
                const auto reader = static_cast<std::uint32_t>(row);
                reading.top = static_cast<std::uint32_t>(step.kept - 1U);
                reading.node = static_cast<std::uint32_t>(step.node);
                reading.loss = static_cast<std::uint32_t>(step.taken);
                reading.flags |= fresh && step.taken != 0U ? std::uint32_t{material_loss_reading_fresh} : 0U;
                plan_.readings.push_back(reading);
                const auto below = self(ground, {.reader = reader}, unseen(ground));
                const auto other = self(second, {.reader = reader, .flags = material_loss_reading_second}, unseen(second));
                rows[row - 1U] = {.at = at, .before = below, .second = other};
                return row;
            };
            return at.surface != 0U ? opened() : 0U;
        };
        const auto root = read(end, {}, true);
        plan_.rows = std::max(plan_.rows, rows.size());
        return {.rows = std::move(rows), .root = root};
    }

    auto form_again(Formed_chain& chain, Placed end, const Exposure& exposure) -> void {
        const auto& rows = exposure.rows;
        const auto first = plan_.readings.size() - rows.size();
        const auto events = std::ranges::count_if(rows, [&](const Exposed& row) { return stage_at(row.at).loss != material_loss_none; });
        const auto marks = std::min(static_cast<std::size_t>(events), std::size_t{material_mark_depths});
        auto& shown = chain.steps[end];
        std::ranges::for_each(std::views::indices(marks + 1U), [&](std::size_t mark) {
            plan_.steps.push_back({.work = Forming_work::depths, .first = first, .count = rows.size(), .mark = mark});
            const auto formed = form_rows(chain, exposure, mark);
            Forming_step merged{.node = shown.node, .before = formed, .replaced = shown.after, .spanned = end.spanned, .work = Forming_work::merge, .worn = 1U, .mark = mark};
            merged.kept = mark == marks ? ++plan_.depths : 0U;
            merged.after = shown.after = ++values_;
            plan_.steps.push_back(std::move(merged));
        });
        chain.states[end] = shown.after;
        shown.kept = plan_.depths;
    }

    auto form_rows(Formed_chain& chain, const Exposure& exposure, std::size_t mark) -> std::size_t {
        const auto& rows = exposure.rows;
        std::map<Placed, std::size_t> starts{};
        std::vector<std::size_t> states(rows.size() + 1U);
        std::ranges::for_each(std::views::enumerate(rows) | std::views::reverse, [&](const auto& entry) {
            const auto& [index, row] = entry;
            const auto worn = static_cast<std::size_t>(index) + 1U;
            const auto ground = ground_of(chain, row.at);
            auto step = chain.steps[row.at];
            step.before = row.before != 0U ? states[row.before] : state_of(starts, ground);
            step.second = row.second != 0U ? states[row.second] : second_of(row.at).transform([&](Placed input) { return state_of(starts, input); }).value_or(0U);
            step.after = states[worn] = ++values_;
            step.top = std::exchange(step.kept, 0U);
            step.mark = mark;
            step.base = ground.surface != 0U ? chain.steps[ground].kept : 0U;
            step.worn = worn;
            plan_.steps.push_back(std::move(step));
        });
        return states[exposure.root];
    }

    auto shown_alone() const -> std::size_t {
        const auto ends = [](const Forming_step& step) static { return step.work == Forming_work::merge && step.mark == 0U && step.spanned <= 0.0F; };
        const bool once = plan_.places == 0U && std::ranges::count_if(plan_.steps, ends) == 1;
        const auto event = once ? std::ranges::find_if(plan_.steps, ends)->node + 1U : 0U;
        std::set<std::size_t> under{};
        const auto visit = [&](this const auto& self, std::size_t surface) -> void {
            const bool fresh = surface != 0U && under.insert(surface).second;
            std::ranges::for_each(std::views::indices(fresh ? 1 : 0), [&](int) {
                self(stages_[surface - 1U].before);
                self(stages_[surface - 1U].second.value_or(0U));
            });
        };
        visit(event);
        under.erase(event);
        const auto lies = [&](std::size_t surface) { return under.contains(surface); };
        const auto bares = [&](const auto& numbered) {
            const auto& [index, stage] = numbered;
            const auto surface = static_cast<std::size_t>(index) + 1U;
            return std::ranges::any_of(stage.named, lies) || (surface != event && !lies(surface) && (lies(stage.before) || lies(stage.second.value_or(0U))));
        };
        return std::ranges::any_of(std::views::enumerate(stages_.first(end_)), bares) ? 0U : event;
    }

    // --- [SLOTS]

    auto assign_slots() -> void {
        const auto numbered = std::views::enumerate(plan_.steps);
        plan_.last.assign(values_ + 1U, 0U);
        std::ranges::for_each(numbered, [&](const auto& entry) {
            const auto& [index, step] = entry;
            std::ranges::for_each(std::views::concat(step.held(), std::views::single(step.after), step.named), [&](std::size_t value) { plan_.last[value] = static_cast<std::size_t>(index); });
        });
        plan_.last[plan_.end] = plan_.steps.size();
        plan_.slots.assign(values_ + 1U, 0U);
        std::vector<std::size_t> ends{};
        std::ranges::for_each(numbered | std::views::filter([](const auto& entry) static { return std::get<1>(entry).after != 0U; }), [&](const auto& entry) {
            const auto& [index, step] = entry;
            const auto at = static_cast<std::size_t>(index);
            const auto origin = step.replaced != 0U ? step.replaced : step.before;
            const bool follows = origin != 0U && plan_.last[origin] == at && std::ranges::count(step.held(), origin) == 1;
            const auto free = follows ? std::ranges::next(ends.begin(), static_cast<std::ptrdiff_t>(plan_.slots[origin])) : std::ranges::find_if(ends, [=](std::size_t end) { return end < at; });
            plan_.slots[step.after] = static_cast<std::size_t>(free - ends.begin());
            auto& slot = free != ends.end() ? *free : ends.emplace_back();
            slot = plan_.last[step.after];
        });
        plan_.states = ends.size();
    }

    std::span<const Stage_inputs> stages_;
    std::size_t end_;
    Forming_plan plan_{};
    std::size_t values_{};
    std::map<Placed, Found_break> breaks_{};
    std::map<Placed, Formed_chain> evened_{};
};

auto forms(const Forming_step& step) -> bool { return step.work == Forming_work::loss || step.work == Forming_work::stage; }

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto Forming_plan::before(std::size_t node) const -> std::size_t {
    return static_cast<std::size_t>(std::ranges::find_if(steps, [=](const Forming_step& step) { return forms(step) && step.node >= node; }) - steps.begin());
}

auto Forming_plan::live_at(std::size_t step) const -> std::vector<std::size_t> {
    return steps | std::views::take(step) | std::views::transform(&Forming_step::after) | std::views::filter([this, step](std::size_t value) {
        return value != 0U && last[value] >= step;
    }) | std::ranges::to<std::vector>();
}

auto Forming_plan::nodes() const -> std::vector<std::size_t> {
    return steps | std::views::filter(forms) | std::views::transform(&Forming_step::node) | std::ranges::to<std::set>() | std::ranges::to<std::vector>();
}

auto plan_formings(std::span<const Stage_inputs> stages, std::size_t surface) -> Forming_plan { return Planner{stages, surface}.planned(); }

}
