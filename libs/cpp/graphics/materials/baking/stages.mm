#include "stages.hxx"

#import <Metal/MTLTexture.h>
#include <glaze/core/meta.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <compare>
#include <concepts>
#include <expected>
#include <functional>
#include <limits>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "graphics/materials/loss.h"
#include "graphics/materials/sampling/pages.h"
#include "graphics/materials/weathering/exposure.h"
#include "graphics/scheduling/plan.hxx"

using graphics::scheduling::bytes;
using graphics::scheduling::Digest;
using graphics::scheduling::filled;
using graphics::scheduling::Pass;
using graphics::scheduling::Range;

namespace graphics::materials {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto depth_size = sizeof(packed_float3);
constexpr auto worn_size = sizeof(material_worn_depth);
constexpr Texels sample_size{.x = 64, .y = 64};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto rounded(double value) -> double {
    int octave{};
    const auto share = std::frexp(value, &octave);
    return std::ldexp(std::rint(share * 8.0), octave);
}

auto workload_of(const Catalog& catalog, const Node& node, float texel) -> std::uint64_t {
    const auto add = [](Digest held, double value) static { return held.add(std::bit_cast<std::uint64_t>(value)); };
    const auto answered_by = [&](Digest held, const field_response& response) {
        return std::ranges::fold_left(data::outcomes::borrowed(response.knots.first, response.knots.count), add(held, response.knots.count), [&](Digest sum, const field_knot& knot) {
            return std::ranges::fold_left(
                std::array{knot.value.x, knot.value.y, knot.value.z, knot.value.w}, sum, [&](Digest total, float lane) { return add(total, rounded(static_cast<double>(lane))); });
        });
    };
    const auto stated = [&](this const auto& self, Digest held, const Definition& of, std::span<const std::byte> record) -> Digest {
        return std::ranges::fold_left(std::views::zip(of.parameters, of.parts), held, [&](Digest sum, const auto& row) -> Digest {
            const auto& [parameter, part] = row;
            const auto own = record.subspan(parameter.offset);
            const auto entries = [&](Digest begun, std::span<const std::byte> rows, std::size_t count) {
                return std::ranges::fold_left(std::views::indices(count), begun, [&](Digest total, std::size_t index) { return self(total, *part, rows.subspan(index * part->size, part->size)); });
            };
            const auto numbers = [&] {
                const bool draws = (parameter.flags & material_parameter_flags_seed) != 0U;
                const auto words = draws ? 0UZ : std::size_t{std::max(1U, parameter.count)} * parameter.lanes;
                return std::ranges::fold_left(std::views::indices(words), sum, [&](Digest total, std::size_t index) {
                    return add(total, with_scalar(parameter.scalar, [&]<typename Number> {
                        const auto value = static_cast<double>(got<Number>(own.subspan(index * sizeof(Number))));
                        return std::integral<Number> ? value : rounded(value);
                    }));
                });
            };
            const auto rows = [&] {
                const auto list = got<field_knot_rows>(own);
                const void* const first = list.first;
                return entries(add(sum, list.count), data::outcomes::borrowed(static_cast<const std::byte*>(first), list.count * part->size), list.count);
            };
            switch (parameter.kind) {
            case material_parameter_kind_number:
            case material_parameter_kind_color:
            case material_parameter_kind_choice:
            case material_parameter_kind_entry:
            case material_parameter_kind_surface:
            case material_parameter_kind_field:
                return numbers();
            case material_parameter_kind_word:
            case material_parameter_kind_picture:
                return sum;
            case material_parameter_kind_part:
                return entries(sum, own, std::max(1U, parameter.count));
            case material_parameter_kind_rows:
                return rows();
            case material_parameter_kind_guide:
                return answered_by(sum, got<material_guide>(own).response);
            case material_parameter_kind_response:
                return answered_by(sum, got<field_response>(own));
            }
            __builtin_verbose_trap("material_parameter_kind", "the kind is no enumerator");
        });
    };
    const auto begun = stated(add(Digest{}, std::ilogb(texel)), *catalog.record(node.stage), node.made.record);
    return std::ranges::fold_left(node.made.controls, begun, [&](Digest held, const field_control& control) {
        return answered_by(std::ranges::fold_left(std::array{control.offset, control.lanes, control.rows, control.row}, held, add), control.response);
    }).value();
}

}

// --- [TILES]

struct Stages::Tile_run {
    Tile_run(Stages& formed, const Tile& over, shading_kernel_origin copy, std::size_t surface, Kept_tile kept = {})
        : stages{formed}, tile{over}, continued{copy}, count{surface}, held{std::move(kept)} {}

    Tile_run(const Tile_run&) = delete;

    Stages& stages;
    const Tile& tile;
    shading_kernel_origin continued;
    std::size_t count;
    Kept_tile held;
    const Forming_plan& plan{stages.plans[count]};
    const Library& library{*stages.program->library};
    Recorder& recorder{stages.recorder};
    std::vector<std::size_t> scoped{};
    std::map<std::size_t, std::vector<std::size_t>> evaluated{};

    // --- [STORAGE]

    auto scratch(const std::string& name, std::size_t entries, std::size_t size) const -> id<MTLBuffer> _Nullable {
        return entries != 0U ? stages.scratch_buffer(name, entries * size * stages.tile_texels()) : nil;
    }

    auto state(std::size_t value) const -> id<MTLBuffer> {
        const auto kept = held.states.find(value);
        const auto shared = [&] {
            const auto copy = continued.x + 2U * continued.y;
            return stages.scratch_buffer("state " + std::to_string(copy) + ' ' + std::to_string(plan.slots[value]), library.state_size * stages.tile_texels() / (copy != 0U ? stages.parts : 1U));
        };
        return kept != held.states.end() ? kept->second : shared();
    }

    auto known(std::size_t value) const -> id<MTLBuffer> _Nullable { return value != 0U ? state(value) : nil; }

    auto depths() const -> id<MTLBuffer> _Nullable { return held.history[0] != nil ? held.history[0] : scratch("depths", stages.most(&Forming_plan::depths), depth_size); }

    auto losses() const -> id<MTLBuffer> _Nullable { return held.history[1] != nil ? held.history[1] : scratch("losses", stages.most(&Forming_plan::losses), sizeof(material_stored_loss)); }

    auto places() const -> id<MTLBuffer> _Nullable { return held.history[2] != nil ? held.history[2] : scratch("places", stages.most(&Forming_plan::places), stages.place_size); }

    auto worn() const -> id<MTLBuffer> _Nullable { return scratch("worn", stages.most(&Forming_plan::rows), worn_size); }

    auto reached() const -> id<MTLBuffer> _Nullable { return scratch("reached", stages.most(&Forming_plan::rows) != 0U ? 2U : 0U, sizeof(float)); }

    auto risen() const -> id<MTLBuffer> _Nullable { return scratch("risen", stages.sampling ? plan.rows : 0U, sizeof(float)); }

    auto range(id<MTLBuffer> _Nullable buffer, std::size_t entry, std::size_t size) const -> std::optional<Range> {
        return filled(entry != 0U ? buffer : nil).transform([&](id<MTLBuffer> found) { return Range{.buffer = found, .offset = (entry - 1U) * size * stages.tile_texels()}; });
    }

    auto address(id<MTLBuffer> _Nullable buffer, std::size_t entry, std::size_t size) const -> std::uint64_t {
        return range(buffer, entry, size).transform([](const Range& found) static { return found.buffer.gpuAddress + found.offset; }).value_or(0U);
    }

    static auto bind(Pass& pass, std::size_t slot, std::optional<Range> found) -> void {
        std::ranges::for_each(found, [&](const Range& range) { pass.arguments.push_back({.slot = slot, .value = range}); });
    }

    auto region() const -> material_region { return stages.domain.region(tile, stages.side, continued); }

    auto standing(const Forming_step& step, material_region settings) const -> material_region {
        settings.moved = tile.points != nullptr || ((step.place != 0U || step.spanned > 0.0F) && stages.domain.bounds.positions == nullptr) ? 1U : 0U;
        settings.spanned = step.spanned;
        return settings;
    }

    // --- [HISTORY]

    auto remember(Pass& pass, const material_history& history) const -> void {
        pass.arguments.push_back({.slot = material_history_slot, .value = bytes(stages.losing ? history : material_history{.inactive = 1U})});
        std::ranges::for_each(std::views::indices(stages.losing ? 1 : 0), [&](int) {
            const auto reach = [](std::vector<id<MTLAllocation>>& into, id<MTLBuffer> _Nullable buffer) static {
                std::ranges::for_each(filled(buffer), [&](id<MTLBuffer> found) { into.push_back(found); });
            };
            const bool shows = history.worn != 0U;
            reach(history.kept != 0U ? pass.written : pass.reached, (history.kept | history.top) != 0U ? depths() : nil);
            reach(pass.reached, history.taken != 0U ? losses() : nil);
            reach(pass.written, history.risen != 0U ? risen() : nil);
            reach(pass.reached, shows ? worn() : nil);
            reach(pass.reached, shows ? reached() : nil);
        });
    }

    auto sunk(const Forming_step& step) const -> float { return step.worn == 0U && plan.shown != 0U ? stages.sunken[step.node] : 0.0F; }

    auto below(const Forming_step& step) const -> material_history {
        material_history history{};
        history.worn = address(worn(), step.worn, worn_size);
        history.reached = address(reached(), step.worn != 0U ? 1U : 0U, sizeof(float));
        history.border = address(reached(), step.worn != 0U ? 2U : 0U, sizeof(float));
        history.place = static_cast<std::uint32_t>(step.mark);
        history.sunk = sunk(step);
        return history;
    }

    // --- [SURROUNDINGS]

    auto surveyed(std::optional<std::size_t> Stage_surveys::* part, std::size_t surface) const -> std::optional<const Relief_survey&> {
        const auto& found = stages.surveys;
        const auto measured = [&](const Relief_survey& survey) { return survey.around && !stages.bare ? std::optional<const Relief_survey&>{survey} : std::nullopt; };
        return found.at(found.sites[surface].*part).and_then(measured);
    }

    auto surround(const Forming_step& step, std::optional<const Relief_survey&> survey, id<MTLBuffer> _Nullable before, id<MTLBuffer> after) const -> void {
        std::ranges::for_each(survey, [&](const Relief_survey& found) {
            const auto& maps = *found.around;
            auto settings = standing(step, stages.region_within(tile, continued, found));
            settings.finest = maps.finest;
            settings.lane = maps.lane;
            recorder.enqueue(stages.supplied(tile.placed(Recorder::pass({.name = "material_surrounded"},
                tile,
                {maps.sky, maps.ground, maps.runoff, maps.regions, maps.heights, maps.washed, maps.soil, maps.unworn},
                {{3U, before}, {4U, after}, {5U, step.worn != 0U ? reached() : nil}},
                settings))));
        });
    }

    auto exposes(const Forming_step& step) const -> bool { return surveyed(&Stage_surveys::input, step.node + 1U).has_value(); }

    auto ground_of(const Forming_step& step) -> id<MTLBuffer> {
        const std::vector wanted{step.node, step.before, step.worn};
        const auto exposed = [&] {
            const id<MTLBuffer> buffer = stages.scratch_buffer("exposure input", library.state_size * stages.tile_texels());
            surround(step, std::exchange(scoped, wanted) != wanted ? surveyed(&Stage_surveys::input, step.node + 1U) : std::nullopt, state(step.before), buffer);
            return buffer;
        };
        return exposes(step) ? exposed() : state(step.before);
    }

    // --- [FIELDS]

    auto evaluate(const Forming_step& step, id<MTLBuffer> ground, std::size_t evaluation) -> void {
        auto& fields = stages.evaluations;
        const auto& stated = fields.plan().evaluations[evaluation];
        const auto& named = stages.inputs[step.node].named;
        const auto before = std::size_t{stages.program->surfaces.nodes[step.node].before};
        const auto value = [&](std::size_t surface) { return surface == before ? step.met() : step.named[static_cast<std::size_t>(std::ranges::find(named, surface) - named.begin())]; };
        const bool follows = stated.before == before;
        std::vector wanted{value(stated.before), follows ? step.worn : 0U, follows ? step.mark : 0U, follows && (sunk(step) > 0.0F || exposes(step)) ? step.node + 1U : 0U};
        wanted.append_range(stated.surfaces | std::views::transform(value));
        std::ranges::for_each(std::views::indices(std::exchange(evaluated[evaluation], wanted) != wanted ? 1 : 0), [&](int) {
            const auto survey = stages.surveys.behind(evaluation);
            auto settings = standing(step, survey ? stages.region_within(tile, continued, *survey) : region());
            settings.windowed = survey ? 1U : 0U;
            std::ranges::for_each(std::views::indices(stages.pricing ? 0 : 1), [&](int) { fields.supply(evaluation, stages.surveys.maps_of(evaluation)); });
            auto pass = fields.evaluating(stages.losing, tile, settings, evaluation, [&](std::size_t surface) { return surface == before && step.found == 0U ? ground : state(value(surface)); });
            pass.workload = work_of(step, stages.field_workloads[evaluation]);
            remember(pass, follows ? below(step) : material_history{});
            pass = tile.placed(std::move(pass));
            recorder.enqueue(stated.measured.empty() ? pass : stages.supplied(pass));
        });
    }

    // --- [STEPS]

    static auto work_of(const Forming_step& step, std::uint64_t workload) -> std::uint64_t { return step.worn != 0U ? ~workload : workload; }

    MEANING("Whether two states lie in storage of their own") auto apart(std::size_t from, std::size_t into) const -> bool {
        return from != 0U && from != into && (held.states.contains(from) || held.states.contains(into) || plan.slots[from] != plan.slots[into]);
    }

    auto copy(id<MTLBuffer> before, id<MTLBuffer> after, id<MTLBuffer> _Nullable within) const -> void {
        recorder.enqueue(Recorder::pass({.name = "material_copied"}, tile, {}, {{3U, before}, {4U, after}, {5U, within}}, region()));
    }

    auto called(const Forming_step& step, id<MTLBuffer> ground, const std::map<std::size_t, id<MTLBuffer> _Nullable>& buffers) -> Pass {
        std::ranges::for_each(stages.evaluations.needed(step.node), [&](std::size_t evaluation) { evaluate(step, ground, evaluation); });
        const auto& name = stages.program->surfaces.nodes[step.node].stage;
        const bool varied = !stages.evaluations.plan().stages[step.node].controls.empty();
        auto settings = region();
        settings.node = stages.identifying && stages.keeping ? static_cast<std::uint32_t>(step.node + 1U) : 0U;
        auto pass = Recorder::pass(stage_kernel(step.work == Forming_work::loss ? lost_kernel(name, stages.inputs[step.node].loss) : name, varied, stages.losing, stages.program->parts[step.node]),
            tile,
            {},
            buffers,
            settings);
        stages.evaluations.bind(pass, step.node);
        pass.workload = work_of(step, stages.workloads[step.node]);
        return pass;
    }

    auto start(const Forming_step& step) const -> void {
        const auto& bounds = stages.domain.bounds;
        const auto maps = stages.placement.value_or(Placement_maps{});
        auto settings = standing(step, region());
        settings.finest = stages.surveys.finest();
        auto placing = stages.supplied(tile.placed(Recorder::pass({.name = "material_placed"},
            tile,
            {id<MTLTexture>{bounds.positions}, id<MTLTexture>{bounds.charts}, maps.distances, maps.units},
            {{3U, maps.stock}, {4U, state(step.after)}, {5U, maps.rows}, {6U, maps.outlines}, {8U, maps.regions}},
            settings)));
        bind(placing, 7U, range(places(), step.place, stages.place_size));
        recorder.enqueue(placing);
        surround(step, surveyed(&Stage_surveys::output, 0U), nil, state(step.after));
    }

    auto lose(const Forming_step& step) -> void {
        const id<MTLBuffer> ground = ground_of(step);
        auto measuring = called(step, ground, {{3U, ground}});
        bind(measuring, 4U, range(losses(), step.taken, sizeof(material_stored_loss)));
        bind(measuring, 5U, range(places(), step.moved, stages.place_size));
        recorder.enqueue(measuring);
    }

    auto form(const Forming_step& step) -> void {
        const id<MTLBuffer> ground = ground_of(step);
        const id<MTLBuffer> after = state(step.after);
        const std::array read{known(step.found), known(step.level), known(step.second_level)};
        auto forming = called(step, ground, {{4U, after}, {5U, known(step.second)}});
        auto history = below(step);
        history.kept = address(depths(), step.kept, depth_size);
        history.top = address(depths(), step.top, depth_size);
        history.base = address(depths(), step.base, depth_size);
        history.taken = address(losses(), step.taken, sizeof(material_stored_loss));
        history.found = address(read[0], 1U, 1U);
        history.risen = address(risen(), step.worn, sizeof(float));
        history.level = address(read[1], 1U, 1U);
        history.second_level = address(read[2], 1U, 1U);
        history.spanned = step.level != 0U ? stages.inputs[step.node].spanned : 0.0F;
        forming.reached.append_range(read | std::views::transform([](id<MTLBuffer> _Nullable buffer) static { return filled(buffer); }) | std::views::join);
        remember(forming, history);
        std::ranges::for_each(std::views::indices(exposes(step) || apart(step.before, step.after) ? 1 : 0), [&](int) { copy(ground, after, step.worn != 0U ? reached() : nil); });
        recorder.enqueue(forming);
        std::ranges::for_each(std::views::indices(stages.restates(step) ? 1 : 0), [&](int) {
            auto finishing = stages.supplied(Recorder::pass(stage_kernel("material_finished", false, stages.losing), tile, {}, {{4U, after}}, standing(step, region())));
            material_history kept{};
            kept.kept = history.kept;
            remember(finishing, kept);
            recorder.enqueue(finishing);
        });
        surround(step, surveyed(&Stage_surveys::output, step.node + 1U), nil, after);
    }

    auto read_depths(const Forming_step& step) const -> void {
        auto reading = Recorder::pass({.name = "material_depths"}, tile, {}, {{3U, depths()}, {4U, worn()}, {5U, reached()}, {6U, losses()}}, region());
        bind(reading, 0U, filled(stages.reading_rows[count]).transform([&](id<MTLBuffer> found) { return Range{.buffer = found, .offset = step.first * sizeof(material_loss_reading)}; }));
        reading.arguments.push_back({.slot = 1U, .value = bytes(static_cast<std::uint32_t>(step.count))});
        reading.arguments.push_back({.slot = 7U, .value = std::as_bytes(std::span{stages.sunken}) | std::ranges::to<std::vector>()});
        reading.arguments.push_back({.slot = 8U, .value = bytes(static_cast<std::uint32_t>(step.mark))});
        recorder.enqueue(reading);
    }

    auto merge(const Forming_step& step) const -> void {
        const id<MTLBuffer> after = state(step.after);
        std::ranges::for_each(std::views::indices(apart(step.replaced, step.after) ? 1 : 0), [&](int) { copy(state(step.replaced), after, nil); });
        auto merging = Recorder::pass({.name = "material_merged"}, tile, {}, {{3U, state(step.before)}, {4U, after}, {5U, reached()}}, region());
        bind(merging, 6U, range(depths(), step.kept, depth_size));
        recorder.enqueue(merging);
    }

    auto read_sample(id<MTLBuffer> into) const -> void {
        auto reading = Recorder::pass({.name = "material_sampled"}, tile, {}, {{4U, worn()}, {6U, risen()}, {7U, into}}, region());
        reading.arguments.push_back({.slot = 1U, .value = bytes(static_cast<std::uint32_t>(plan.rows))});
        recorder.enqueue(reading);
    }

    auto run(std::size_t begun = 0UZ) -> void {
        const auto operation = [](Forming_work work) static -> void (*)(Tile_run&, const Forming_step&) {
            switch (work) {
            case Forming_work::start:
                return [](Tile_run& run, const Forming_step& step) static { run.start(step); };
            case Forming_work::loss:
                return [](Tile_run& run, const Forming_step& step) static { run.lose(step); };
            case Forming_work::stage:
                return [](Tile_run& run, const Forming_step& step) static { run.form(step); };
            case Forming_work::depths:
                return [](Tile_run& run, const Forming_step& step) static { run.read_depths(step); };
            case Forming_work::merge:
                return [](Tile_run& run, const Forming_step& step) static { run.merge(step); };
            }
            __builtin_verbose_trap("Forming_work", "the work is no enumerator");
        };
        std::ranges::for_each(plan.steps | std::views::drop(begun), [&](const Forming_step& step) { operation(step.work)(*this, step); });
    }
};

// --- [STORAGE]

auto Stages::open(std::shared_ptr<const Program> stated) -> void {
    program = std::move(stated);
    scratched.clear();
    unsettled.clear();
    sampled = false;
    evaluations.open(program);
    const auto& library = *program->library;
    const auto& catalog = *library.catalog;
    const auto& [nodes, fields] = std::tie(program->surfaces.nodes, program->surfaces.fields);
    const auto texel = domain.bounds.placement.texel;
    const auto repeats = [&](const Node& node) {
        auto earlier = node.before > 0U ? nodes[node.before - 1U] : Node{};
        earlier.before = node.before;
        return alike(earlier, node);
    };
    const auto input = [&](std::tuple<std::ptrdiff_t, const Node&> numbered) {
        const auto& [index, node] = numbered;
        const auto loss = library.loss_of(node.stage);
        const bool meets = loss == material_loss_none || (node.stage != glz::name_v<material_weathering> && !repeats(node));
        const auto spanned = program->spans[static_cast<std::size_t>(index)];
        const auto definition = catalog.record(node.stage);
        const bool joins = definition && definition->surfaces == 2U;
        Stage_inputs made{
            .before = node.before, .second = joins ? std::optional<std::size_t>{node.second} : std::nullopt, .loss = loss, .meets = meets, .spanned = spanned > 2.0F * texel ? spanned : 0.0F
        };
        std::ranges::for_each(evaluations.needed(static_cast<std::size_t>(index)), [&](std::size_t evaluation) {
            const auto& read = evaluations.plan().evaluations[evaluation];
            std::ranges::for_each(std::views::concat(std::views::single(read.before), read.surfaces),
                [&](std::uint32_t surface) { made.named.insert(made.named.end(), surface == node.before || std::ranges::contains(made.named, surface) ? 0U : 1U, surface); });
        });
        return made;
    };
    const auto evaluated = [&](const Field_evaluation& evaluation) {
        return std::ranges::fold_left(evaluation.results, Digest{}, [&](Digest held, std::uint32_t field) { return held.add(workload_of(catalog, fields[field - 1U], texel)); }).value();
    };
    inputs.assign_range(std::views::enumerate(nodes) | std::views::transform(input));
    losing = remembers(library, nodes, program->spans);
    plans.assign_range(std::views::indices(nodes.size() + 1U) | std::views::transform([this](std::size_t surface) { return plan_formings(inputs, surface); }));
    reading_rows.assign_range(plans | std::views::transform([this](const Forming_plan& plan)->id<MTLBuffer> _Nullable { return plan.readings.empty() ? nil : recorder.storing.copy(plan.readings); }));
    place_size = most(&Forming_plan::places) != 0U ? library.stride("material_placed", 7U) : 0U;
    workloads.assign_range(nodes | std::views::transform([&](const Node& node) { return workload_of(catalog, node, texel); }));
    field_workloads.assign_range(evaluations.plan().evaluations | std::views::transform(evaluated));
    sunken.resize(nodes.size());
    evaluations.resize(side);
}

auto Stages::supplied(Pass pass) const -> Pass { return environment.supply(std::move(pass), placement.value_or(Placement_maps{}).relief); }

auto Stages::restates(const Forming_step& step) const -> bool { return step.work == Forming_work::stage && step.node + 1U == program->surfaces.graph.formed && environment.restates(); }

auto Stages::resize(std::uint32_t across) -> void {
    side = across;
    scratched.clear();
    cuts.clear();
    unsettled.clear();
    evaluations.resize(across);
}

auto Stages::most(std::size_t Forming_plan::* part) const -> std::size_t {
    return std::ranges::max(plans | std::views::transform([part](const Forming_plan& plan) { return plan.*part; }));
}

auto Stages::history_bytes(std::size_t depths, std::size_t losses, std::size_t places) const -> std::array<std::size_t, 3U> {
    return {depths * depth_size, losses * sizeof(material_stored_loss), places * place_size};
}

auto Stages::tile_bytes() const -> std::size_t {
    const auto& library = *program->library;
    const auto states = most(&Forming_plan::states) * library.state_size;
    const auto copies = domain.bounds.overlap > 0.0F ? 3U * states / parts : 0U;
    const auto exposure = std::ranges::contains(program->surfaces.nodes, glz::name_v<material_weathering>, &Node::stage) ? library.state_size : 0U;
    const auto kept = history_bytes(most(&Forming_plan::depths), most(&Forming_plan::losses), most(&Forming_plan::places));
    const auto history = std::ranges::fold_left(kept, most(&Forming_plan::rows) * worn_size + (losing ? 2U * sizeof(float) : 0UZ), std::plus{});
    return std::max(states + copies + exposure + history + evaluations.texel_bytes(), 1UZ);
}

auto Stages::fitting_side(double bytes, std::uint32_t reduction) const -> std::uint32_t {
    constexpr auto largest = 512U;
    const auto room = std::min(bytes, static_cast<double>(recorder.storing.memory.device.maxBufferLength));
    const auto available = std::sqrt(room / static_cast<double>(tile_bytes()));
    const auto requested = std::max(reduction, std::bit_ceil(std::min(largest, std::max(domain.bounds.width, domain.bounds.height))));
    const auto permitted = static_cast<std::uint32_t>(std::clamp(available, 1.0, static_cast<double>(requested)));
    return std::min(permitted, std::max(reduction, std::bit_floor(permitted)));
}

auto Stages::scratch_buffer(const std::string& name, std::size_t size) -> id<MTLBuffer> {
    const auto room = [&] {
        const auto found = scratched.find(name);
        return found != scratched.end() ? found->second : scratched.emplace(name, recorder.storing.room<std::byte>(size)).first->second;
    };
    return pricing ? id<MTLBuffer>{} : room();
}

auto Stages::forget() -> void {
    cuts.clear();
    unsettled.clear();
    scratched.clear();
    placement.reset();
    evaluations.forget();
    keeping = false;
    side = 0U;
}

// --- [KEPT_SURFACES]

auto Stages::keep(const Window& source, std::uint32_t reduction, std::span<const Tile> tiles, double room) -> void {
    const Cut_place place{.source = source, .reduction = reduction, .identifying = identifying, .tiles = tiles | std::views::transform([](const Tile& tile) static {
                              return std::array{tile.first.x, tile.first.y, tile.width, tile.height};
                          }) | std::ranges::to<std::vector>()};
    const auto rows = std::ranges::fold_left(tiles | std::views::transform(&Tile::height), 0UZ, std::plus{});
    const auto& plan = plans.back();
    const auto bytes_of = [&](const Surface_cut& cut) {
        const auto history = cut.begun.size() < plan.steps.size() ? std::ranges::fold_left(history_bytes(plan.depths, plan.losses, plan.places), 0UZ, std::plus{}) : 0UZ;
        const auto states = plan.live_at(cut.begun.size()).size() * program->library->state_size;
        return static_cast<double>(side) * static_cast<double>(states * rows + history * side * tiles.size());
    };
    const bool moved = std::exchange(cut_place, place) != place;
    std::ranges::for_each(cuts | std::views::take(moved ? cuts.size() : 0UZ), [](Surface_cut& cut) static { cut.tiles.clear(); });
    const bool finished = domain.bounds.overlap > 0.0F || (!cuts.empty() && cuts.back().begun.size() == plan.steps.size());
    cuts.insert(cuts.end(), finished ? 0U : 1U, Surface_cut{.begun = plan.steps});
    auto stated = std::ranges::fold_left(cuts, std::pair{std::vector<Surface_cut>{}, 0.0}, [&](std::pair<std::vector<Surface_cut>, double> held, const Surface_cut& cut) {
        const auto size = bytes_of(cut);
        const bool fits = held.second + size <= room;
        held.first.insert(held.first.end(), fits ? 1U : 0U, cut);
        held.second += fits ? size : 0.0;
        return held;
    });
    cuts = std::move(stated.first);
}

auto Stages::drop(std::size_t surface) -> void { surface == 0U ? cuts.clear() : shorten(surface - 1U); }

auto Stages::holds(const Kept_tile& kept, std::size_t begun) const -> bool {
    const auto& plan = plans.back();
    const auto reaches = [this](id<MTLBuffer> _Nullable buffer, std::size_t size) { return buffer.length >= size * tile_texels(); };
    return std::ranges::all_of(plan.live_at(begun), [&](std::size_t value) { return kept.states.contains(value); })
           && (begun == plan.steps.size() || std::ranges::equal(kept.history, history_bytes(plan.depths, plan.losses, plan.places), reaches));
}

auto Stages::shorten(std::size_t unchanged) -> void {
    const auto& plan = plans.back();
    const auto at = plan.before(unchanged);
    const auto alike = [](const Forming_step& one, const Forming_step& other) static { return std::is_eq(one <=> other); };
    const auto shared = [&](const Surface_cut& cut) { return std::min(at, static_cast<std::size_t>(std::ranges::mismatch(cut.begun, plan.steps, alike).in1 - cut.begun.begin())); };
    std::erase_if(cuts, [&](const Surface_cut& cut) {
        const auto left = shared(cut);
        return left == 0U || (left < cut.begun.size() && std::ranges::none_of(cut.tiles | std::views::values, [&](const Kept_tile& kept) { return holds(kept, left); }));
    });
    std::ranges::for_each(cuts, [&](Surface_cut& cut) { cut.begun.resize(shared(cut)); });
    const auto twice = std::ranges::unique(cuts, {}, [](const Surface_cut& cut) static { return cut.begun.size(); });
    cuts.erase(twice.begin(), twice.end());
}

auto Stages::sheltered(std::size_t surface) const -> bool {
    const auto wears = [this](std::size_t node) {
        const auto definition = program->library->catalog->record(program->surfaces.nodes[node].stage);
        return !definition || definition->role == material_role_wear;
    };
    return surveys.measured_before(surface) || std::ranges::any_of(plans[surface].nodes(), wears);
}

auto Stages::keep_before(std::size_t unchanged) -> void {
    const auto& plan = plans.back();
    const auto at = plan.before(unchanged);
    shorten(unchanged);
    const bool fresh = unchanged > 0U && at < plan.steps.size() && (cuts.empty() || cuts.back().begun.size() < at);
    cuts.insert(cuts.end(), fresh ? 1U : 0U, Surface_cut{.begun = plan.steps | std::views::take(at) | std::ranges::to<std::vector>()});
    inherit(sunken, unchanged);
}

auto Stages::inherit(std::span<const float> depths, std::size_t unchanged) -> void {
    const bool lost = plans.back().shown == 0U && std::ranges::any_of(depths, [](float depth) static { return depth > 0.0F; });
    std::ranges::for_each(cuts | std::views::take(lost ? cuts.size() : 0UZ), [](Surface_cut& cut) static { cut.tiles.clear(); });
    auto next = depths | std::views::take(lost ? 0UZ : std::min({unchanged, depths.size(), sunken.size()})) | std::ranges::to<std::vector>();
    next.resize(sunken.size());
    sunken = std::move(next);
    sampled = sampled || std::ranges::any_of(cuts, [](const Surface_cut& cut) static { return !cut.tiles.empty(); });
}

auto Stages::follow(const Stages& first, std::size_t unchanged) -> void {
    cuts = side == first.side ? first.cuts : std::vector<Surface_cut>{};
    cut_place = first.cut_place;
    shorten(unchanged);
    inherit(first.sunken, unchanged);
}

// --- [EVEN_DEPTHS]

auto Stages::samples() const -> bool {
    constexpr auto worth = 16.0;
    return !sampled && plans.back().shown != 0U && domain.all().texels() >= worth * Window{.size = sample_size}.texels();
}

auto Stages::sample() -> void {
    const auto shown = plans.back().shown;
    const auto& readings = plans[shown].readings;
    const auto across = static_cast<std::uint32_t>(std::min({sample_size.x, std::int64_t{side}, domain.extent.x, domain.extent.y}));
    const Tile middle{.first = {.x = (domain.bounds.width - across) / 2U, .y = (domain.bounds.height - across) / 2U}, .width = across, .height = across};
    const auto measured = [&] {
        const id<MTLBuffer> into = recorder.storing.copy(std::vector(plans[shown].rows, material_sampled_depth{.least = std::numeric_limits<float>::infinity()}));
        std::ranges::fill(sunken, 0.0F);
        sampling = true;
        Tile_run run{*this, middle, {}, shown};
        run.run();
        run.read_sample(into);
        sampling = false;
        scratched.erase("risen");
        return recorder.landed<material_sampled_depth>(into) | std::ranges::to<std::vector>();
    };
    const auto depths = recorder.land ? measured() : std::vector<material_sampled_depth>{};
    const auto found = std::views::zip(readings, depths);
    const auto strays = [&](const auto& row) {
        const auto& [surface, own] = row;
        const auto differs = [&](const auto& other) { return std::get<0>(other).node == surface.node && std::is_neq(std::get<1>(other).least <=> own.least); };
        return own.least > 0.0F && (own.risen > own.least / static_cast<float>(material_evenness) || std::ranges::any_of(found, differs));
    };
    const bool even = std::ranges::none_of(found, strays);
    std::ranges::for_each(found | std::views::take(even ? readings.size() : 0U), [this](const auto& row) { sunken[std::get<0>(row).node] = std::get<1>(row).least; });
    sampled = !depths.empty();
}

auto Stages::finish_keeping() -> void {
    const auto whole = plans.back().steps.size();
    const auto latest = std::ranges::find_last_if(cuts, [=](const Surface_cut& cut) { return cut.begun.size() < whole; });
    const auto held = latest.empty() ? whole : latest.front().begun.size();
    std::erase_if(cuts, [=](const Surface_cut& cut) { return cut.begun.size() < held; });
    settle();
}

auto Stages::revert() -> void {
    std::ranges::for_each(unsettled, [this](const Pending_tile& tile) {
        std::ranges::for_each(cuts | std::views::filter([&](const Surface_cut& cut) { return cut.begun.size() == tile.steps; }), [&](Surface_cut& cut) { cut.tiles.erase(tile.key); });
    });
    settle();
}

// --- [FORMING]

auto Stages::region_within(const Tile& tile, shading_kernel_origin continued, const Relief_survey& survey) const -> material_region {
    auto settings = domain.region(tile, side, continued);
    const auto place = [&](int axis, std::uint32_t first) { return survey.mapped.spans(axis, domain.extent) ? first : static_cast<std::uint32_t>(tile.lattice[axis] - survey.mapped.first[axis]); };
    settings.mapped = {.x = place(0, tile.first.x), .y = place(1, tile.first.y)};
    settings.measured = domain.over(survey.mapped);
    return settings;
}

auto Stages::passes_over(const Window& window, std::size_t count) -> std::vector<scheduling::Step> {
    std::vector<scheduling::Step> made{};
    const Tile whole{.width = static_cast<std::uint32_t>(window.size.x), .height = static_cast<std::uint32_t>(window.size.y)};
    const auto collect = [&](std::span<const scheduling::Step> steps) -> std::expected<void, scheduling::Failure> {
        made.append_range(steps);
        return {};
    };
    const auto sent = std::exchange(recorder.send, collect);
    pricing = true;
    Tile_run{*this, whole, {}, count}.run();
    pricing = false;
    recorder.send = sent;
    return made;
}

auto Stages::form(const Tile& tile, shading_kernel_origin continued, std::size_t count) -> id<MTLBuffer> {
    const auto& plan = plans[count];
    const std::array key{tile.first.x, tile.first.y, tile.width, tile.height, continued.x, continued.y};
    const bool finishes = keeping && count + 1U == plans.size();
    const auto texels = std::size_t{side} * tile.height;
    const auto resumes = [&](const Surface_cut& cut) {
        const auto found = cut.tiles.find(key);
        return finishes && found != cut.tiles.end() && holds(found->second, cut.begun.size());
    };
    const auto resumed = std::ranges::find_last_if(cuts, resumes);
    const auto begun = resumed.empty() ? 0UZ : resumed.front().begun.size();
    const auto kept = data::outcomes::borrowed(resumed.begin(), resumed.end()).and_then([&](const Surface_cut& cut) { return data::outcomes::find(cut.tiles, key); });
    Tile_run run{*this, tile, continued, count, kept.value_or(Kept_tile{})};
    auto taking = cuts | std::views::filter([&](const Surface_cut& cut) { return finishes && cut.begun.size() > begun; });
    const auto owned = [&](id<MTLBuffer> _Nullable held, std::size_t size) { return held == nil && size > 0U ? recorder.storing.room<std::byte>(size * tile_texels()) : held; };
    std::ranges::for_each(taking, [&](const Surface_cut& cut) {
        std::ranges::for_each(plan.live_at(cut.begun.size()), [&](std::size_t value) {
            const auto [entry, fresh] = run.held.states.try_emplace(value, nil);
            entry->second = fresh ? recorder.storing.room<std::byte>(program->library->state_size * texels) : entry->second;
        });
        const auto history = cut.begun.size() == plan.steps.size() ? std::array<std::size_t, 3U>{} : history_bytes(plan.depths, plan.losses, plan.places);
        std::ranges::transform(run.held.history, history, run.held.history.begin(), owned);
    });
    run.run(begun);
    std::ranges::for_each(taking, [&](Surface_cut& cut) {
        const auto at = cut.begun.size();
        auto states = plan.live_at(at) | std::views::transform([&](std::size_t value) { return std::pair{value, run.state(value)}; });
        cut.tiles[key] = {.states = states | std::ranges::to<std::map<std::size_t, id<MTLBuffer>>>(), .history = at == plan.steps.size() ? decltype(Kept_tile::history){} : run.held.history};
        unsettled.push_back({.steps = at, .key = key});
    });
    return run.state(plan.end);
}

}
