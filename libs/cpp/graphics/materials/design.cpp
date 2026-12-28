#include "design.hpp"

#include <glaze/json/generic.hpp>
#include <glaze/json/read.hpp>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <concepts>
#include <expected>
#include <format>
#include <functional>
#include <iterator>
#include <optional>
#include <ranges>
#include <set>
#include <span>
#include <string_view>
#include <tuple>
#include <utility>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/traversal.hpp"
#include "graphics/scheduling/outcome.hpp"
#include "textiles/weave.hpp"

using data::outcomes::borrowed;
using data::outcomes::each;
using graphics::scheduling::contain;
using graphics::scheduling::viewed;

namespace graphics::materials {
namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array<std::string_view, 7U> design_words{"given", "formed", "weathered", "fields", "chains", "variants", "source"};
constexpr std::string_view constant_field{"field_value"};

// --- [TYPES] ---------------------------------------------------------------------------

struct Laying {
    Laying* _Nullable around{};
    const std::map<std::string, Step>* fields;
    const std::map<std::string, Source>* _Nullable handed{};
    std::string place{};
    std::string counting{};
    std::uint32_t pass{};
    std::map<std::string, std::uint32_t> surfaces{};
    std::map<std::string, std::uint32_t> numbers{};
};

struct Spot {
    std::reference_wrapper<Step> step;
    std::size_t used;
};

struct Opened {
    std::reference_wrapper<Node> node;
    Record record;
};

struct Change {
    std::string place{};
    glz::generic value{};
    bool inserts{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PLACES]

auto tokens(std::string_view place) -> std::vector<std::string> {
    const auto split = [](std::string_view held) static {
        return held
               | std::views::chunk_by([](char before, char after) static { return before != '.' && after != '.' && after != '['; })
               | std::views::transform([](const auto& part) static { return part | std::ranges::to<std::string>(); })
               | std::views::filter([](const std::string& part) static { return part != "."; })
               | std::ranges::to<std::vector>();
    };
    constexpr std::string_view opening{"variants."};
    const auto variant = [&] {
        const auto rest = place.substr(opening.size());
        const auto dot = std::min(rest.find('.'), rest.size());
        std::vector<std::string> made{"variants", std::string{rest.substr(0U, dot)}};
        made.insert(made.end(), dot < rest.size() ? 1U : 0U, std::string{rest.substr(std::min(dot + 1U, rest.size()))});
        return made;
    };
    return place.starts_with(opening) ? variant() : split(place);
}

auto index_in(std::span<const std::string> steps) -> std::optional<std::size_t> { return steps.empty() ? std::nullopt : index_of(steps.back()); }

auto place_of(std::span<const std::string> steps) -> std::string {
    return std::ranges::fold_left(steps, std::string{}, [](const std::string& held, const std::string& token) static { return joined(held, token); });
}

auto nested(std::span<const std::string> steps, glz::generic value) -> glz::generic {
    return std::ranges::fold_left(steps | std::views::reverse, std::move(value), [](glz::generic inner, const std::string& token) static {
        glz::generic::object_t made{};
        made[token] = std::move(inner);
        return glz::generic(std::move(made));
    });
}

auto found(const glz::generic& root [[clang::lifetimebound]], std::span<const std::string> steps) -> std::optional<const glz::generic&> {
    return std::ranges::fold_left(steps, std::optional<const glz::generic&>{root}, [](std::optional<const glz::generic&> held, const std::string& token) static {
        return held.and_then([&](const glz::generic& value) -> std::optional<const glz::generic&> {
            const auto* const rows = value.get_if<glz::generic::array_t>();
            const auto listed = [&] {
                const auto named = std::ranges::find_if(*rows, [&](const glz::generic& row) { return text_in(row, "name") == token; });
                const auto index = index_of(token);
                return named != rows->end() ? std::optional<const glz::generic&>{*named} : index && *index < rows->size() ? std::optional<const glz::generic&>{(*rows)[*index]} : std::nullopt;
            };
            return rows != nullptr ? listed() : member(value, token);
        });
    });
}

auto step_in(std::vector<Step>& held, std::span<const std::string> steps, std::size_t used) -> std::optional<Spot> {
    const auto named = used < steps.size() ? std::ranges::find_if(held, [&](const Step& one) { return !one.record.name.empty() && one.record.name == steps[used]; }) : held.end();
    const auto index = named != held.end() ? std::optional{static_cast<std::size_t>(named - held.begin())} : used < steps.size() ? index_of(steps[used]) : std::nullopt;
    const auto deeper = [&] {
        auto& step = held[*index];
        const auto next = used + 1U;
        auto* const input = next >= steps.size() ? nullptr : steps[next] == "on" ? &step.on : steps[next] == "with" ? &step.with : nullptr;
        const auto inner = input != nullptr && input->has_value() ? step_in((*input)->steps, steps, next + 1U) : std::nullopt;
        return inner.value_or(Spot{.step = step, .used = next});
    };
    return index && *index < held.size() ? std::optional{deeper()} : std::nullopt;
}

auto step_at(Document& document, std::span<const std::string> steps) -> std::optional<Spot> {
    const auto word = [&](std::size_t index) { return index < steps.size() ? std::string_view{steps[index]} : std::string_view{}; };
    const auto field = [](std::map<std::string, Step>& held, std::string_view name, std::size_t used) static {
        const auto known = held.find(std::string{name});
        return known != held.end() ? std::optional{Spot{.step = known->second, .used = used}} : std::nullopt;
    };
    const auto chain = [&] -> std::optional<Spot> {
        const auto known = document.chains.find(std::string{word(1U)});
        return known == document.chains.end() ? std::nullopt
               : word(2U) == "stages"         ? step_in(known->second.stages, steps, 3U)
               : word(2U) == "fields"         ? field(known->second.fields, word(3U), 4U)
                                              : std::nullopt;
    };
    return word(0U) == "formed"      ? step_in(document.formed, steps, 1U)
           : word(0U) == "weathered" ? step_in(document.weathered, steps, 1U)
           : word(0U) == "fields"    ? field(document.fields, word(1U), 2U)
           : word(0U) == "chains"    ? chain()
                                     : std::nullopt;
}

// --- [TRAVERSAL]

auto each_step(std::vector<Step>& held, const std::function<void(Step&)>& visit) -> void {
    std::ranges::for_each(held, [&](Step& step) { each_step(step, visit); });
}

auto each_step(std::map<std::string, Step>& held, const std::function<void(Step&)>& visit) -> void {
    std::ranges::for_each(held | std::views::values, [&](Step& step) { each_step(step, visit); });
}

auto each_step(Chain& held, const std::function<void(Step&)>& visit) -> void {
    each_step(held.fields, visit);
    each_step(held.stages, visit);
}

auto each_outer_step(Document& held, const std::function<void(Step&)>& visit) -> void {
    std::ranges::for_each(held.given | std::views::values, [&](std::vector<Step>& rows) { each_step(rows, visit); });
    each_step(held.formed, visit);
    each_step(held.weathered, visit);
    each_step(held.fields, visit);
}

auto each_step(Document& held, const std::function<void(Step&)>& visit) -> void {
    each_outer_step(held, visit);
    std::ranges::for_each(held.chains | std::views::values, [&](Chain& chain) { each_step(chain, visit); });
}

auto lists_in(Record& record, auto wanted) -> std::vector<std::pair<const material_parameter*, Value*>> {
    std::vector<std::pair<const material_parameter*, Value*>> made{};
    each_value(record, [&](const std::string& place, const material_parameter& parameter, Value& value) {
        made.insert(made.end(), parameter.kind == material_parameter_kind_rows && wanted(place, parameter) ? 1U : 0U, std::pair{&parameter, &value});
    });
    return made;
}

// --- [RENAMING]

auto rename(Document& document, std::span<const std::string> steps, const std::string& before, const std::string& after) -> void {
    const auto chain = steps.size() > 1U && steps.front() == "chains" ? document.chains.find(steps[1]) : document.chains.end();
    const auto spot = step_at(document, steps);
    const bool inside = chain != document.chains.end();
    const bool whole = spot && spot->used == steps.size();
    const bool drawn = whole && spot->step.get().record.definition != nullptr && spot->step.get().record.definition->role == material_role_field;
    const auto title = [&](std::string& held) { held = held == before ? after : held; };
    const auto key = [&](auto& rows) {
        auto held = rows.extract(before);
        std::ranges::for_each(borrowed(held.empty() ? nullptr : &held), [&](auto& row) {
            row.key() = after;
            rows.insert(std::move(row));
        });
    };
    const auto controls = [&](Step& step, auto names) {
        each_control(
            step.record, [&](const std::string&, const material_parameter& parameter, Control& control) { std::ranges::for_each(borrowed(names(parameter) ? &control.name : nullptr), title); });
    };
    const auto field = [&](Step& step) { each_source(step, [&](Source& held) { title(held.name); }); };
    const auto surface = [&](Step& step) {
        const auto input = [&](Input& held) { title(held.surface); };
        std::ranges::for_each(step.on, input);
        std::ranges::for_each(step.with, input);
        controls(step, [](const material_parameter& parameter) static { return parameter.kind == material_parameter_kind_surface; });
    };
    const auto handed = [&](Step& step) {
        std::ranges::for_each(borrowed(step.chain == chain->first ? &step : nullptr), [&](Step& laid) {
            key(laid.handed);
            title(laid.repeat.field);
        });
    };
    const auto entries = [&](const Spot& held) {
        controls(held.step, [&](const material_parameter& parameter) { return parameter.kind == material_parameter_kind_entry && parameter.part == steps[steps.size() - 2U]; });
    };
    const auto chains = [&] {
        key(document.chains);
        each_step(document, [&](Step& step) { title(step.chain); });
    };
    const auto fields = [&] {
        key(document.fields);
        each_outer_step(document, field);
        std::ranges::for_each(
            document.chains | std::views::values | std::views::filter([&](const Chain& held) { return !held.fields.contains(before); }), [&](Chain& held) { each_step(held, field); });
    };
    const auto chain_fields = [&] {
        key(chain->second.fields);
        each_step(chain->second, field);
        each_step(document, handed);
    };
    steps.size() == 2U && steps.front() == "chains"   ? chains()
    : steps.size() == 2U && steps.front() == "fields" ? fields()
    : inside && drawn && steps.size() == 4U           ? chain_fields()
    : !whole                                          ? static_cast<void>(std::ranges::for_each(spot, entries))
    : inside                                          ? each_step(chain->second, surface)
                                                      : each_outer_step(document, surface);
}

// --- [DECODING]

auto fields_of(const Catalog& catalog, std::map<std::string, Step>& held, const glz::generic& value, const std::string& place) -> std::expected<void, Refusal> {
    const Decoder fields{.catalog = catalog, .fields_only = true};
    return change_named(held, value, place, [&](Step& step, const glz::generic& stated, const std::string& at) { return fields.step(step, stated, at).transform([&] { step.record.name.clear(); }); });
}

auto chain_of(const Catalog& catalog, Chain& held, const glz::generic& value, const std::string& place, const std::string& inserted) -> std::expected<void, Refusal> {
    const Decoder stages{.catalog = catalog, .inserted = inserted};
    const auto* const object = value.get_if<glz::generic::object_t>();
    const auto listed = [&](const glz::generic& stated, const std::string& at) { return stages.steps(held.stages, stated, at); };
    const auto fields = [&](const glz::generic& stated, const std::string& at) { return fields_of(catalog, held.fields, stated, at); };
    return value.is_array()    ? listed(value, joined(place, "stages"))
           : object != nullptr ? read_object(*object, place, "a chain", {{.name = "stages", .read = listed}, {.name = "fields", .read = fields}})
                               : refused(material_refusal_unfit, place, "is no chain. A chain is a list of stages, or an object with stages and fields");
}

auto laid_parts(const glz::generic& listed) -> glz::generic {
    glz::generic::object_t made{};
    std::ranges::for_each(std::array{"fields", "stages"}, [&](const char* key) { std::ranges::for_each(member(listed, key), [&](const glz::generic& part) { made[key] = part; }); });
    return made;
}

auto write_variant(Variant& held, const glz::generic& value, const std::string& place) -> std::expected<void, Refusal> {
    const auto* const object = value.get_if<glz::generic::object_t>();
    const auto approve = [&](const glz::generic& item) -> std::expected<void, Refusal> {
        const auto* const on = item.get_if<bool>();
        held.approved = on != nullptr && *on;
        return on != nullptr ? accepted() : refused(material_refusal_unfit, joined(place, "approved"), "is neither true nor false");
    };
    const auto edit = [&](const glz::generic& item) -> std::expected<void, Refusal> {
        const auto* const rows = item.get_if<glz::generic::object_t>();
        held.edits = rows != nullptr ? *rows : held.edits;
        return held.approved     ? refused(material_refusal_approved, place, "is approved. Clear its approved to change it")
               : rows != nullptr ? accepted()
                                 : refused(material_refusal_unfit, joined(place, "edits"), "is no object of places and values");
    };
    const auto key = [&](const auto& row) -> std::expected<void, Refusal> {
        const auto write = [&] { return accepted().transform([&] { held.edits[row.first] = row.second; }); };
        return row.first == "approved" ? accepted()
               : row.first == "edits"  ? edit(row.second)
               : held.approved         ? refused(material_refusal_approved, place, "is approved. Clear its approved to change it")
                                       : write();
    };
    return object == nullptr ? refused(material_refusal_unfit, place, "is no variant. A variant is an object with edits") : each(*object, key).and_then([&] {
        const auto approved = member(value, "approved");
        return approved ? approve(*approved) : accepted();
    });
}

auto decoded(const Catalog& catalog, Document& held, const glz::generic& value, const std::string& inserted = {}) -> std::expected<void, Refusal> {
    const Decoder stages{.catalog = catalog, .inserted = inserted};
    const auto* const object = value.get_if<glz::generic::object_t>();
    const auto list = [&](std::vector<Step>& into [[clang::lifetimebound]]) { return [&](const glz::generic& stated, const std::string& at) { return stages.steps(into, stated, at); }; };
    const auto chain = [&](Chain& into, const glz::generic& stated, const std::string& at) { return chain_of(catalog, into, stated, at, inserted); };
    const auto given = [&](const glz::generic& stated, const std::string& at) {
        return change_named(
            held.given, stated, at, [&](std::vector<Step>& rows, const glz::generic& item, const std::string& spot) { return stages.rows(rows, spot.substr(at.size() + 1U), item, spot); });
    };
    return object == nullptr ? refused(material_refusal_unfit, {}, "is no object")
                             : read_object(*object,
                                   {},
                                   "a design and names no stage or field of it",
                                   {{.name = "given", .read = given},
                                       {.name = "formed", .read = list(held.formed)},
                                       {.name = "weathered", .read = list(held.weathered)},
                                       {.name = "fields", .read = [&](const glz::generic& stated, const std::string& at) { return fields_of(catalog, held.fields, stated, at); }},
                                       {.name = "chains", .read = [&](const glz::generic& stated, const std::string& at) { return change_named(held.chains, stated, at, chain); }},
                                       {.name = "variants", .read = [&](const glz::generic& stated, const std::string& at) { return change_named(held.variants, stated, at, write_variant); }},
                                       {.name = "source", .read = std::bind_front(write_text, std::ref(held.source))}});
}

auto parsed(std::string_view text) -> std::expected<glz::generic, Refusal> {
    glz::generic made{};
    const auto fault = glz::read<glz::opts{.null_terminated = false}>(made, text);
    return fault ? refused(material_refusal_malformed, {}, std::format("is no JSON: {}", glz::format_error(fault, text))) : std::expected<glz::generic, Refusal>{std::move(made)};
}

// --- [ENCODING]

auto step_json(const Step& held) -> glz::generic { return json_of(held); }

auto steps_json(const std::vector<Step>& held) -> glz::generic { return held | std::views::transform(step_json) | std::ranges::to<glz::generic::array_t>(); }

auto named_json(const auto& rows, auto json) -> std::optional<glz::generic> {
    glz::generic::object_t made{};
    std::ranges::for_each(rows, [&](const auto& row) { made[row.first] = json(row.second); });
    return made.empty() ? std::nullopt : std::optional{glz::generic(std::move(made))};
}

auto rows_json(const std::vector<Step>& held) -> glz::generic {
    return held | std::views::transform([](const Step& row) static {
        auto made = json_of(row);
        made.get_object().erase(std::string_view{"stage"});
        return made;
    }) | std::ranges::to<glz::generic::array_t>();
}

auto chain_json(const Chain& held) -> glz::generic {
    glz::generic::object_t made{};
    set(made, "fields", named_json(held.fields, step_json));
    made["stages"] = steps_json(held.stages);
    return made;
}

auto variant_json(const Variant& held) -> glz::generic {
    glz::generic::object_t made{};
    made["edits"] = glz::generic(held.edits);
    set(made, "approved", held.approved ? std::optional{glz::generic(true)} : std::nullopt);
    return made;
}

auto document_json(const Document& held) -> glz::generic {
    glz::generic::object_t made{};
    set(made, "given", named_json(held.given, rows_json));
    made["formed"] = steps_json(held.formed);
    set(made, "weathered", held.weathered.empty() ? std::nullopt : std::optional{steps_json(held.weathered)});
    set(made, "fields", named_json(held.fields, step_json));
    set(made, "chains", named_json(held.chains, chain_json));
    set(made, "variants", named_json(held.variants, variant_json));
    set(made, "source", text_json(held.source));
    return made;
}

auto standing(const Document& document, std::span<const std::string> steps) -> std::optional<glz::generic> {
    return found(document_json(document), steps).transform([](const glz::generic& held) static { return held; });
}

// --- [BUILDING]

struct Builder {
    std::reference_wrapper<const Catalog> catalog;
    std::reference_wrapper<const Document> document;
    Built made{};
    std::vector<std::string> waiting{};
    std::map<std::string, Chain> shipped{};
    std::set<std::string> taken{};

    auto within(const std::string& key, const std::string& place, auto work) -> std::invoke_result_t<decltype(work)> {
        const auto known = std::ranges::find(waiting, key);
        const auto circle = [&] {
            const auto names = std::ranges::subrange(known, waiting.end()) | std::views::join_with(std::string_view{", then "}) | std::ranges::to<std::string>();
            return refused(material_refusal_circular, place, std::format("waits for itself: {}, then {}", names, key));
        };
        const auto enter = [&] {
            waiting.push_back(key);
            auto outcome = work();
            waiting.pop_back();
            return outcome;
        };
        return known != waiting.end() ? circle() : enter();
    }

    // --- [FIELDS]

    auto numbering(Laying& laying) -> Numbering {
        return {
            .field = [this, &laying](const Source& held, const std::string& place) { return source(held, laying, place); },
            .surface = [this, &laying](const std::string& name, const std::string& place) -> std::expected<std::uint32_t, Refusal> { return surface(name, laying, place); },
            .even = [this, &laying](const Source& held) { return even(held, laying); },
        };
    }

    auto even(const Source& held, const Laying& laying) const -> bool {
        const auto is = [](const Step& step) static { return step.record.definition != nullptr && step.record.definition->name == constant_field; };
        const auto handed = laying.handed != nullptr ? laying.handed->find(held.name) : std::map<std::string, Source>::const_iterator{};
        const auto own = laying.fields->find(held.name);
        return !held.own.empty()                                            ? is(held.own.front())
               : laying.handed != nullptr && handed != laying.handed->end() ? even(handed->second, *laying.around)
               : own != laying.fields->end()                                ? is(own->second)
                                                                            : laying.around != nullptr && even(held, *laying.around);
    }

    auto source(const Source& held, Laying& laying, const std::string& place) -> std::expected<std::uint32_t, Refusal> {
        return held.own.empty() ? named(held.name, laying, place) : placed(held.own.front(), laying, place);
    }

    auto named(const std::string& name, Laying& laying, const std::string& place) -> std::expected<std::uint32_t, Refusal> {
        const auto known = laying.numbers.find(name);
        const auto own = laying.fields->find(name);
        const bool given = laying.handed != nullptr && laying.handed->contains(name);
        const auto spot = std::format("{}fields.{}", laying.place, name);
        const auto counted = [&] {
            auto step = own->second;
            const auto& parameters = step.record.definition->parameters;
            const auto value = std::ranges::find_if(parameters, [](const material_parameter& held) static { return std::string_view{held.name} == "value"; });
            std::ranges::for_each(borrowed(laying.counting == name && value != parameters.end() ? &step.record : nullptr), [&](Record& held) {
                const double pass{laying.pass};
                std::get<std::vector<Control>>(held.values[static_cast<std::size_t>(value - parameters.begin())].held).front() = Control{.lanes = {pass, pass, pass, pass}};
            });
            return placed(step, laying, spot);
        };
        const auto keep = [&](std::uint32_t number) {
            laying.numbers.emplace(name, number);
            return number;
        };
        const auto offers = [&] { return offered(name, keys_of(*laying.fields)); };
        return known != laying.numbers.end() ? std::expected<std::uint32_t, Refusal>{known->second}
               : given                       ? within(spot, place, [&] { return source(laying.handed->at(name), *laying.around, place); }).transform(keep)
               : own != laying.fields->end() ? within(spot, place, counted).transform(keep)
               : laying.around != nullptr    ? named(name, *laying.around, place)
                                             : refused(material_refusal_unknown, place, std::format("follows \"{}\", no field of the design. {}", name, offers()));
    }

    auto placed(const Step& step, Laying& laying, const std::string& place) -> std::expected<std::uint32_t, Refusal> {
        const auto add = [&] {
            auto record = step.record;
            record.name = place.starts_with("fields.") && !place.substr(7U).contains('.') ? place.substr(7U) : std::string{};
            return node(std::move(record), laying, place).transform([&](Node made_node) {
                made.fields.push_back(std::move(made_node));
                return static_cast<std::uint32_t>(made.fields.size());
            });
        };
        return step.record.definition->role == material_role_field ? add() : refused(material_refusal_unfit, place, std::format("is {}, no field", step.record.definition->name));
    }

    auto node(Record record, Laying& laying, const std::string& place) -> std::expected<Node, Refusal> {
        std::ranges::for_each(document.get().given, [&](const auto& row) {
            std::ranges::for_each(lists_in(record, [&](const std::string&, const material_parameter& parameter) { return parameter.part == row.first; }), [&](const auto& list) {
                list.second->held = row.second | std::views::transform(&Step::record) | std::ranges::to<std::vector>();
                taken.insert(row.first);
            });
        });
        return colored(std::move(record), laying, place).and_then([&](const Record& held) { return node_of(catalog, held, place, numbering(laying)); });
    }

    auto colored(Record record, const Laying& laying, const std::string& place) const -> std::expected<Record, Refusal> {
        const auto& colors = catalog.get().colors;
        const auto known = [](this const auto& self, const std::string& name, const Laying& scope) -> bool {
            return scope.fields->contains(name) || (scope.handed != nullptr && scope.handed->contains(name)) || (scope.around != nullptr && self(name, *scope.around));
        };
        const auto names_color = [&](const material_parameter& parameter, const Control& control) {
            const bool whole = parameter.kind == material_parameter_kind_color && control.followers.size() == 1U && control.followers.front().lanes == parameter.lanes;
            return whole && control.followers.front().source.own.empty() && control.followers.front().response.knots.empty() && !known(control.followers.front().source.name, laying);
        };
        auto outcome = accepted();
        each_control(record, [&](const std::string& at, const material_parameter& parameter, Control& control) {
            std::ranges::for_each(borrowed(names_color(parameter, control) ? &control : nullptr), [&](Control& held) {
                const auto follower = std::exchange(held.followers, {}).front();
                const auto found = colors.find(follower.source.name);
                auto offers = keys_of(*laying.fields);
                offers.append_range(colors | std::views::keys);
                std::ranges::copy(found != colors.end() && follower.follows ? std::span{found->second} : std::span<const double>{}, held.lanes.begin());
                outcome = found != colors.end() || !outcome
                              ? outcome
                              : refused(material_refusal_unknown,
                                    joined(place, at),
                                    std::format("is \"{}\", no field of the design and no measured color. {}", follower.source.name, offered(follower.source.name, offers)));
            });
        });
        return outcome.transform([&] { return std::move(record); });
    }

    // --- [STAGES]

    auto surface(const std::string& name, const Laying& laying, const std::string& place) -> std::expected<std::uint32_t, Refusal> {
        const auto known = laying.surfaces.find(name);
        return known != laying.surfaces.end() ? std::expected<std::uint32_t, Refusal>{known->second}
                                              : refused(material_refusal_unknown, place, std::format("is \"{}\", no surface an earlier stage made. {}", name, offered(name, keys_of(laying.surfaces))));
    }

    auto input(const std::optional<Input>& held, Laying& laying, std::uint32_t absent, const std::string& place) -> std::expected<std::uint32_t, Refusal> {
        return !held ? std::expected<std::uint32_t, Refusal>{absent} : !held->surface.empty() ? surface(held->surface, laying, place) : stages(held->steps, laying, 0U, place);
    }

    auto stages(const std::vector<Step>& steps, Laying& laying, std::uint32_t start, const std::string& place) -> std::expected<std::uint32_t, Refusal> {
        return data::outcomes::fold(std::views::indices(steps.size()), start, [&](std::uint32_t last, std::size_t index) {
            const auto& step = steps[index];
            const auto at = indexed(place, index);
            return input(step.on, laying, last, joined(at, "on"))
                .and_then([&](std::uint32_t before) { return step.chain.empty() ? stage(step, laying, before, at) : lay(step, laying, before, at); })
                .and_then([&](std::uint32_t number) {
                    const auto& name = step.record.name;
                    const bool fresh = name.empty() || laying.surfaces.emplace(name, number).second;
                    return fresh ? std::expected<std::uint32_t, Refusal>{number} : refused(material_refusal_repeated, joined(at, "name"), std::format("is \"{}\", which an earlier stage has", name));
                });
        });
    }

    auto stage(const Step& step, Laying& laying, std::uint32_t before, const std::string& place) -> std::expected<std::uint32_t, Refusal> {
        const auto role = step.record.definition->role;
        const bool joins = step.record.definition->surfaces == 2U;
        return role == material_role_field || role == material_role_part ? refused(material_refusal_unfit, place, std::format("is {}, no stage", step.record.definition->name))
               : joins != step.with.has_value() ? refused(material_refusal_unfit, place, joins ? "joins two surfaces and states no with" : "takes one surface and states a with")
                                                : input(step.with, laying, 0U, joined(place, "with")).and_then([&](std::uint32_t second) {
                                                      return node(step.record, laying, place).transform([&](Node made_node) {
                                                          made_node.before = before;
                                                          made_node.second = second;
                                                          made.nodes.push_back(std::move(made_node));
                                                          return static_cast<std::uint32_t>(made.nodes.size());
                                                      });
                                                  });
    }

    auto chain(const std::string& name, const std::string& place) -> std::expected<const Chain*, Refusal> {
        const auto own = document.get().chains.find(name);
        const auto kept = shipped.find(name);
        const auto listed = catalog.get().chains.find(name);
        const auto read = [&] {
            auto& held = shipped[name];
            return chain_of(catalog, held, laid_parts(listed->second), joined("chains", name), {}).transform([&] -> const Chain* { return &held; });
        };
        auto names = keys_of(document.get().chains);
        names.append_range(catalog.get().chains | std::views::keys);
        return own != document.get().chains.end() ? std::expected<const Chain*, Refusal>{&own->second}
               : kept != shipped.end()            ? std::expected<const Chain*, Refusal>{&kept->second}
               : listed != catalog.get().chains.end()
                   ? read()
                   : refused(material_refusal_unknown, joined(place, "chain"), std::format("is \"{}\", no chain of the design or its libraries. {}", name, offered(name, names)));
    }

    auto lay(const Step& step, Laying& laying, std::uint32_t start, const std::string& place) -> std::expected<std::uint32_t, Refusal> {
        const auto inside = joined("chains", step.chain);
        return chain(step.chain, place).and_then([&](const Chain* held) {
            const auto stranger = std::ranges::find_if(step.handed, [&](const auto& row) { return !held->fields.contains(row.first); });
            const auto counted = held->fields.find(step.repeat.field);
            const bool counts = step.repeat.field.empty() || (counted != held->fields.end() && even({.name = step.repeat.field}, {.fields = &held->fields}));
            const auto run = [&] {
                return data::outcomes::fold(std::views::indices(step.repeat.times), start, [&](std::uint32_t last, std::uint32_t pass) {
                    Laying inner{.around = &laying, .fields = &held->fields, .handed = &step.handed, .place = inside + ".", .counting = step.repeat.field, .pass = pass + 1U};
                    return stages(held->stages, inner, last, joined(inside, "stages"));
                });
            };
            return stranger != step.handed.end()
                       ? refused(
                             material_refusal_unknown, joined(joined(place, "fields"), stranger->first), std::format("is no field of {}. {}", inside, offered(stranger->first, keys_of(held->fields))))
                   : !counts ? refused(material_refusal_unknown,
                                   joined(joined(place, "repeat"), "field"),
                                   std::format("is \"{}\", no field_value of {}. {}", step.repeat.field, inside, offered(step.repeat.field, keys_of(held->fields))))
                             : within(inside, place, run);
        });
    }

    // --- [WHOLE]

    auto build() -> std::expected<Built, Refusal> {
        Laying root{.fields = &document.get().fields};
        const auto rest = [&](std::uint32_t) {
            return each(document.get().fields | std::views::keys, [&](const std::string& name) { return named(name, root, joined("fields", name)).transform([](std::uint32_t) static {}); });
        };
        const auto unlaid = [&] {
            return each(document.get().chains | std::views::keys, [&](const std::string& name) {
                Builder scratch{.catalog = catalog, .document = document};
                Laying bare{.fields = &document.get().fields};
                return scratch.lay({.chain = name}, bare, 0U, joined("chains", name)).transform([](std::uint32_t) static {});
            });
        };
        return stages(document.get().formed, root, 0U, "formed")
            .and_then([&](std::uint32_t last) {
                made.formed = last;
                return stages(document.get().weathered, root, last, "weathered");
            })
            .and_then(rest)
            .and_then(unlaid)
            .and_then([&] {
                return each(document.get().given | std::views::keys,
                    [&](const std::string& name) { return taken.contains(name) ? accepted() : refused(material_refusal_absent, joined("given", name), "was given rows no list of the design holds"); });
            })
            .transform([&] { return std::move(made); });
    }
};

// --- [IMPORTING]

auto document_of(const Catalog& catalog, const material_graph& graph) -> std::expected<Document, Refusal> {
    const auto nodes = viewed(graph.nodes, graph.count);
    const auto fields = viewed(graph.fields, graph.field_count);
    const auto formed = graph.formed > 0U ? graph.formed : nodes.size();
    std::vector<std::string> names = nodes | std::views::transform(name_in) | std::ranges::to<std::vector>();
    const auto name = [&](std::uint32_t number) {
        const auto free = [&](std::uint32_t count) { return !std::ranges::contains(names, std::format("surface_{}", count)); };
        const bool known = number > 0U && number <= names.size();
        std::ranges::for_each(borrowed(known && names[number - 1U].empty() ? &names[number - 1U] : nullptr),
            [&](std::string& title) { title = std::format("surface_{}", *std::ranges::find_if(std::views::iota(number), free)); });
        return known ? names[number - 1U] : std::string{};
    };
    const Importer reader{.catalog = catalog, .fields = fields, .surface = name};
    Document made{};
    std::vector<Step> steps{};
    const auto stage = [&](std::size_t index) {
        const auto& node = nodes[index];
        const auto place = index < formed ? indexed("formed", index) : indexed("weathered", index - formed);
        const auto keep = [&](Step step) {
            step.on = node.before == index ? std::nullopt : std::optional{Input{.surface = node.before != 0U ? name(node.before) : std::string{}}};
            step.with = node.second != 0U ? std::optional{Input{.surface = name(node.second)}} : std::nullopt;
            steps.push_back(std::move(step));
        };
        return node.before > index || node.second > index ? refused(material_refusal_malformed, place, "reads a surface formed after it") : reader.step(node, place).transform(keep);
    };
    const auto field = [&](std::size_t index) {
        const auto title = name_in(fields[index]);
        const auto place = joined("fields", title.empty() ? std::to_string(index + 1U) : title);
        const Importer before{.catalog = catalog, .fields = fields.first(index), .surface = name};
        const auto keep = [&](Step step) {
            step.record.name.clear();
            return made.fields.emplace(title, std::move(step)).second ? accepted() : refused(material_refusal_repeated, place, "names an earlier field");
        };
        return title.empty() ? accepted() : before.step(fields[index], place).and_then(keep);
    };
    const auto settle = [&] {
        std::ranges::for_each(std::views::zip(steps, names), [](const auto& row) static { std::get<0>(row).record.name = std::get<1>(row); });
        const auto edge = steps.begin() + static_cast<std::ptrdiff_t>(formed);
        made.formed.assign(std::make_move_iterator(steps.begin()), std::make_move_iterator(edge));
        made.weathered.assign(std::make_move_iterator(edge), std::make_move_iterator(steps.end()));
        return std::move(made);
    };
    return nodes.size() != graph.count || fields.size() != graph.field_count || formed > nodes.size() || !std::in_range<std::uint32_t>(nodes.size())
               ? refused(material_refusal_malformed, {}, "counts nodes or fields it does not hold")
               : each(std::views::indices(fields.size()), field).and_then([&] { return each(std::views::indices(nodes.size()), stage); }).transform(settle);
}

// --- [PARTS]

auto stage_place(const std::vector<Step>& held, const std::string& name, const std::string& place) -> std::string {
    const auto places = std::views::indices(held.size()) | std::views::transform([&](std::size_t index) {
        const auto at = indexed(place, index);
        const auto branch = [&](const std::optional<Input>& input, std::string_view word) { return input ? stage_place(input->steps, name, joined(at, word)) : std::string{}; };
        const auto on = branch(held[index].on, "on");
        return held[index].record.name == name ? at : !on.empty() ? on : branch(held[index].with, "with");
    }) | std::ranges::to<std::vector>();
    const auto first = std::ranges::find_if(places, [](const std::string& at) static { return !at.empty(); });
    return first != places.end() ? *first : std::string{};
}

auto whole_place(const Document& document, std::string_view stated) -> std::string {
    const auto steps = tokens(stated);
    const auto opened_at = [&](const std::string& word) {
        const auto formed = stage_place(document.formed, word, "formed");
        const auto place = formed.empty() ? stage_place(document.weathered, word, "weathered") : formed;
        const bool part = std::ranges::contains(design_words, word);
        return part || (place.empty() && !document.fields.contains(word)) ? word : place.empty() ? joined("fields", word) : place;
    };
    return std::ranges::fold_left(steps, std::string{}, [&](const std::string& held, const std::string& token) {
        const auto rows = token == "[]" ? standing(document, tokens(held)) : std::nullopt;
        return held.empty() ? opened_at(token) : token == "[]" ? indexed(held, rows && rows->is_array() ? rows->get_array().size() : 0UZ) : joined(held, token);
    });
}

auto unique_name(const std::string& wanted, const auto& taken) -> std::string {
    return std::format("{}_{}", wanted, *std::ranges::find_if(std::views::iota(2U), [&](std::uint32_t count) { return !taken.contains(std::format("{}_{}", wanted, count)); }));
}

auto part_of(const Catalog& catalog, const Document& whole, const std::string& place) -> std::expected<Document, Refusal> {
    const auto steps = tokens(place);
    const auto held = standing(whole, steps);
    const bool chain = steps.size() == 2U && steps.front() == "chains";
    const bool field = steps.size() >= 2U && steps[steps.size() - 2U] == "fields";
    const auto local = steps.size() > 2U && steps.front() == "chains" ? whole.chains.find(steps[1]) : whole.chains.end();
    Document made{};
    const auto fill = [&] {
        glz::generic::object_t root{};
        glz::generic::object_t named{};
        const auto copied = [](const glz::generic& row) static { return row; };
        named[steps.back()] = *held;
        made.given = whole.given;
        root["formed"] = chain ? *member(*held, "stages") : held->is_array() ? *held : glz::generic(field ? glz::generic::array_t{} : glz::generic::array_t{*held});
        set(root, "fields", field ? std::optional{glz::generic(named)} : chain ? member(*held, "fields").transform(copied) : std::nullopt);
        return decoded(catalog, made, glz::generic(std::move(root)));
    };
    const auto gather = [&](std::size_t before) {
        auto seen = made;
        const auto want = [&](const std::string& name) {
            const bool near = local != whole.chains.end() && local->second.fields.contains(name);
            const auto& fields = near ? local->second.fields : whole.fields;
            const auto known = fields.find(name);
            made.fields.insert(known, known != fields.end() ? std::next(known) : known);
        };
        each_step(seen, [&](Step& step) {
            const auto laid = whole.chains.find(step.chain);
            each_source(step, [&](const Source& from) { want(from.name); });
            made.chains.insert(laid, laid != whole.chains.end() ? std::next(laid) : laid);
        });
        const auto now = made.fields.size() + made.chains.size();
        return now != before ? std::optional{now} : std::nullopt;
    };
    const auto detach = [&] -> std::expected<void, Refusal> {
        std::set<std::string> own{};
        each_step(made.formed, [&](Step& step) { own.insert(step.record.name); });
        return each(made.formed, [&](Step& step) -> std::expected<void, Refusal> {
            const bool outside = step.on && !step.on->surface.empty() && !own.contains(step.on->surface);
            const bool joins = step.with && !step.with->surface.empty() && !own.contains(step.with->surface);
            step.on = outside ? std::nullopt : step.on;
            return joins ? refused(material_refusal_unfit, joined(place, "with"), std::format("joins \"{}\", which lies outside the part", step.with->surface)) : accepted();
        });
    };
    const bool stands = held && (chain || field || held->is_array() || member(*held, "stage") || member(*held, "chain"));
    return !held     ? refused(material_refusal_absent, place, "does not stand in the design")
           : !stands ? refused(material_refusal_unfit, place, "is no stage, field, chain or list of them")
                     : fill()
                           .and_then([&] {
                               static_cast<void>(data::outcomes::iterate(made.fields.size(), gather));
                               return detach();
                           })
                           .transform([&] {
                               std::erase_if(made.given, [&](const auto& row) {
                                   auto alone = made;
                                   alone.given = {row};
                                   return !built(catalog, alone);
                               });
                               return std::move(made);
                           });
}

// --- [EDITING]

struct Editor {
    std::reference_wrapper<const Catalog> catalog;
    std::reference_wrapper<const Graph> graph;
    Document document;
    std::vector<std::string> added{};

    auto change(const Change& wanted) -> std::expected<void, Refusal> {
        const auto steps = tokens(wanted.place);
        const bool titles = steps.size() > 2U && steps.back() == "name";
        const bool keyed = titles && (steps.size() == 3U || steps.size() == 5U) && (steps[steps.size() - 3U] == "fields" || steps[steps.size() - 3U] == "chains") && steps.front() != "variants";
        const auto shipped = steps.size() > 2U && steps.front() == "chains" ? catalog.get().chains.find(steps[1]) : catalog.get().chains.end();
        const bool brings = shipped != catalog.get().chains.end() && !document.chains.contains(steps[1]);
        const auto bring = [&] { return chain_of(catalog, document.chains[steps[1]], laid_parts(shipped->second), joined("chains", steps[1]), {}); };
        return (brings ? bring() : accepted()).and_then([&] { return keyed ? retitle_key(wanted, steps) : titles ? retitle_value(wanted, steps) : write(wanted, steps); });
    }

    auto write(const Change& wanted, std::span<const std::string> steps) -> std::expected<void, Refusal> {
        return decoded(catalog, document, nested(steps, wanted.value), wanted.inserts ? place_of(steps) : std::string{});
    }

    auto retitle_key(const Change& wanted, std::span<const std::string> steps) -> std::expected<void, Refusal> {
        const auto at = steps.first(steps.size() - 1U);
        const auto* const after = wanted.value.get_if<std::string>();
        const auto beside = [&] {
            auto other = at | std::ranges::to<std::vector>();
            other.back() = *after;
            return standing(document, other);
        };
        return !standing(document, at)                ? refused(material_refusal_absent, place_of(at), "does not stand in the design")
               : after == nullptr || !is_name(*after) ? refused(material_refusal_unfit, wanted.place, "takes a name without a dot or bracket")
               : *after != at.back() && beside()      ? refused(material_refusal_repeated, wanted.place, std::format("is \"{}\", which another has", *after))
                                                      : accepted().transform([&] { rename(document, at, at.back(), *after); });
    }

    auto retitle_value(const Change& wanted, std::span<const std::string> steps) -> std::expected<void, Refusal> {
        const auto held = standing(document, steps);
        const auto before = held && held->is_string() ? held->get_string() : std::string{};
        const auto* const after = wanted.value.get_if<std::string>();
        const auto* const changed = after != nullptr && !before.empty() && *after != before ? after : nullptr;
        return write(wanted, steps).transform([&] {
            std::ranges::for_each(borrowed(changed), [&](const std::string& title) {
                auto place = steps.first(steps.size() - 1U) | std::ranges::to<std::vector>();
                place.back() = place.back() == before ? title : place.back();
                rename(document, place, before, title);
            });
        });
    }

    auto restore(const std::string& place) -> std::expected<void, Refusal> {
        const auto steps = tokens(place);
        const bool varies = steps.size() == 3U && steps.front() == "variants" && steps[2] != "approved";
        const auto held = varies ? document.variants.find(steps[1]) : document.variants.end();
        const auto erase = [&] -> std::expected<void, Refusal> {
            auto& edits = held->second.edits;
            const auto known = edits.find(steps[2]);
            const bool stands = known != edits.end();
            edits.erase(known, stands && !held->second.approved ? std::next(known) : known);
            return held->second.approved ? refused(material_refusal_approved, joined("variants", steps[1]), "is approved. Clear its approved to change it")
                   : stands              ? accepted()
                                         : refused(material_refusal_absent, place, "does not stand in the variant");
        };
        return held != document.variants.end() ? erase() : change({.place = place});
    }

    // --- [VALUES]

    auto text(const material_edit& edit, const std::string& place) -> std::expected<void, Refusal> {
        const auto held = viewed(static_cast<const char*>(edit.value), edit.count);
        const std::string_view stated{held.data(), held.size()};
        return (is_weaving_file(stated) ? weave_of(stated, standing(document, tokens(place))) : parsed(stated))
            .transform_error([&](Refusal refusal) {
                refusal.place = place;
                return refusal;
            })
            .and_then([&](const glz::generic& value) { return change({.place = place, .value = value}); });
    }

    auto lanes(const material_edit& edit, const std::string& place) -> std::expected<void, Refusal> {
        const auto numbers = viewed(static_cast<const double*>(edit.value), edit.count);
        glz::generic::object_t held{};
        held["value"] = numbers.size() == 1U ? glz::generic(numbers.front())
                                             : glz::generic(numbers | std::views::transform([](double number) static { return glz::generic(number); }) | std::ranges::to<glz::generic::array_t>());
        held["follows"] = glz::generic(false);
        return numbers.empty() ? refused(material_refusal_malformed, place, "was given no numbers") : change({.place = place, .value = glz::generic(std::move(held))});
    }

    auto node(const material_edit& edit, const std::string& place) -> std::expected<void, Refusal> {
        const auto& given = *static_cast<const material_node*>(edit.value);
        const auto held = standing(document, tokens(place));
        const auto surface = surface_names();
        const auto taken = [&](const char* key, std::uint32_t number) -> std::optional<glz::generic> {
            const auto name = surface(number);
            const auto kept = held.and_then([&](const glz::generic& row) { return member(row, key); }).transform([](const glz::generic& row) static { return row; });
            return number == 0U ? std::nullopt : name.empty() ? kept : text_json(name);
        };
        return importer(surface).step(given, place).and_then([&](const Step& step) {
            auto made = json_of(step).get_object();
            set(made, "on", taken("on", given.before));
            set(made, "with", taken("with", given.second));
            return change({.place = place, .value = glz::generic(std::move(made))});
        });
    }

    auto control(const material_edit& edit, const std::string& place) -> std::expected<void, Refusal> {
        const auto& given = *static_cast<const field_control*>(edit.value);
        return importer({}).source(given.field, joined(place, "field")).and_then([&](const Source& from) { return change({.place = place, .value = json_of(given, from)}); });
    }

    auto surface_names() const -> std::function<std::string(std::uint32_t)> {
        return
            [stages = viewed(graph.get().graph.nodes, graph.get().graph.count)](std::uint32_t number) { return number > 0U && number <= stages.size() ? name_in(stages[number - 1U]) : std::string{}; };
    }

    auto importer(std::function<std::string(std::uint32_t)> surface) const -> Importer {
        return {.catalog = catalog, .fields = viewed(graph.get().graph.fields, graph.get().graph.field_count), .surface = std::move(surface), .added = added};
    }

    // --- [STAGES]

    auto listed(const std::string& place, const glz::generic& value) -> std::expected<void, Refusal> {
        const auto steps = tokens(place);
        return change({.place = place, .value = value, .inserts = index_in(steps).has_value()});
    }

    auto design(const material_design& given, const std::string& place) -> std::expected<void, Refusal> {
        auto part = given.document;
        const auto steps = tokens(place);
        const auto apart = [&](const auto& mine, const auto& theirs, auto json) {
            return theirs
                   | std::views::filter([&](const auto& row) {
                         const auto held = mine.find(row.first);
                         return held != mine.end() && text_of(json(held->second)) != text_of(json(row.second));
                     })
                   | std::views::keys
                   | std::ranges::to<std::vector<std::string>>();
        };
        const auto part_names = [&](std::string_view list, const auto& mine, const auto& theirs, auto json) {
            std::ranges::for_each(apart(mine, theirs, json), [&](const std::string& name) { rename(part, std::array{std::string{list}, name}, name, unique_name(name, mine)); });
        };
        part_names("fields", document.fields, part.fields, step_json);
        part_names("chains", document.chains, part.chains, chain_json);
        document.given.merge(std::map{part.given});
        document.fields.merge(std::map{part.fields});
        document.chains.merge(std::map{part.chains});
        auto stages = steps_json(part.formed).get_array();
        stages.append_range(steps_json(part.weathered).get_array());
        const auto held = standing(document, steps);
        const auto first = index_in(steps);
        const auto count = held && held->is_array() ? held->get_array().size() : 0UZ;
        const auto list = first ? place_of(std::span{steps}.first(steps.size() - 1U)) : place;
        const auto insert = [&] { return each(std::views::indices(stages.size()), [&](std::size_t index) { return listed(indexed(list, first.value_or(count) + index), stages[index]); }); };
        return first || count > 0U ? insert() : change({.place = place, .value = glz::generic(stages)});
    }

    auto transfer(const std::string& from, const std::string& place, bool moves) -> std::expected<void, Refusal> {
        const auto origin = tokens(from);
        const auto target = tokens(place);
        const auto held = standing(document, origin);
        const auto source_index = index_in(origin);
        const auto target_index = index_in(target);
        const bool shares = !origin.empty() && !target.empty() && place_of(std::span{origin}.first(origin.size() - 1U)) == place_of(std::span{target}.first(target.size() - 1U));
        const bool shifts = shares && source_index && target_index && *target_index <= *source_index;
        const bool renames = moves && shares && !source_index && !target_index;
        auto value = held.value_or(glz::generic{});
        auto* const titled = moves ? nullptr : value.get_if<glz::generic::object_t>();
        std::ranges::for_each(borrowed(titled), [](glz::generic::object_t& rows) static { rows.erase(std::string_view{"name"}); });
        const auto drop = [&] {
            const auto old = shifts ? indexed(place_of(std::span{origin}.first(origin.size() - 1U)), *source_index + 1U) : from;
            return change({.place = old});
        };
        const auto rename = [&] { return change({.place = joined(from, "name"), .value = glz::generic(std::string_view{target.back()})}); };
        return !held ? refused(material_refusal_absent, from, "does not stand in the design") : renames ? rename() : listed(place, value).and_then([&] { return moves ? drop() : accepted(); });
    }

    // --- [VARIANTS]

    auto varied(const std::string& name) const -> std::expected<Document, Refusal> {
        const auto held = document.variants.find(name);
        Editor other{.catalog = catalog, .graph = graph, .document = document};
        const auto run = [&] {
            return each(held->second.edits, [&](const auto& row) { return other.change({.place = whole_place(other.document, row.first), .value = row.second}); }).transform([&] {
                return std::move(other.document);
            });
        };
        return held == document.variants.end() ? refused(material_refusal_unknown, joined("variants", name), std::format("is no variant of the design. {}", offered(name, keys_of(document.variants))))
                                               : run();
    }

    static auto carry(Record& held, const Record& other, const Source& field, const std::string& place) -> std::expected<void, Refusal> {
        return each_pair(held, other, place, [&](const std::string& at, const material_parameter& parameter, Value& own, const Value& there) -> std::expected<void, Refusal> {
            const auto* const ends = std::get_if<std::vector<Control>>(&there.held);
            const auto* const parts = std::get_if<std::vector<Record>>(&there.held);
            const auto* const picture = std::get_if<Picture>(&there.held);
            const auto number = [&](const auto& pair) -> std::expected<void, Refusal> {
                const auto& [control, end] = pair;
                const bool same = control.name == end.name && std::ranges::equal(control.lanes, end.lanes, [](double one, double two) static { return std::is_eq(one <=> two); });
                const bool plain = parameter.case_count == 0U && control.followers.empty() && end.followers.empty() && control.name == end.name;
                const auto follow = [&] {
                    control.followers = {
                        {.source = field,
                            .response = {.knots = {{.at = 0.0F, .value = control.lanes}, {.at = 1.0F, .value = end.lanes}}, .blend = field_blend_linear},
                            .lane = field_lane_x,
                            .lanes = parameter.lanes}
                    };
                    own.stated = true;
                    return accepted();
                };
                return same ? accepted() : plain ? follow() : refused(material_refusal_unfit, at, "differs from the variant by more than a number, so no field carries one into the other");
            };
            const auto rows = parts != nullptr ? std::get<std::vector<Record>>(own.held).size() : 0UZ;
            return ends != nullptr                             ? each(std::views::zip(std::get<std::vector<Control>>(own.held), *ends), number)
                   : parts != nullptr && rows != parts->size() ? refused(material_refusal_unfit, at, std::format("holds {} entries and the variant {}", rows, parts->size()))
                   : picture != nullptr && picture->path != std::get<Picture>(own.held).path
                       ? refused(material_refusal_unfit, at, "shows another picture in the variant, so no field carries one into the other")
                       : accepted();
        });
    }

    auto blend(const Document& other, const Source& field) -> std::expected<void, Refusal> {
        const auto lists = [&](std::vector<Step>& mine, const std::vector<Step>& theirs, const std::string& place) {
            return each(std::views::indices(std::max(mine.size(), theirs.size())), [&](std::size_t index) {
                const auto at = indexed(place, index);
                const auto* const definition = index < mine.size() ? mine[index].record.definition : nullptr;
                const bool paired = index < mine.size() && index < theirs.size() && definition == theirs[index].record.definition && mine[index].chain == theirs[index].chain;
                return !paired                 ? refused(material_refusal_unfit, at, "is another stage in the variant, so no field carries one into the other")
                       : definition == nullptr ? accepted()
                                               : carry(mine[index].record, theirs[index].record, field, at);
            });
        };
        const auto given = [&] {
            std::ranges::for_each(other.given | std::views::keys, [&](const std::string& name) { document.given.try_emplace(name); });
            return each(document.given, [&](auto& row) {
                const auto theirs = other.given.find(row.first);
                return lists(row.second, theirs != other.given.end() ? theirs->second : std::vector<Step>{}, joined("given", row.first));
            });
        };
        return lists(document.formed, other.formed, "formed").and_then([&] { return lists(document.weathered, other.weathered, "weathered"); }).and_then(given);
    }

    auto variant(const std::string& name, const std::string& place) -> std::expected<void, Refusal> {
        const auto steps = tokens(place);
        const bool named = steps.size() == 2U && steps.front() == "fields";
        const auto take = [&](Document other) { return accepted().transform([&] { document = std::move(other); }); };
        return !steps.empty() && !named ? refused(material_refusal_unfit, place, "is no field. A variant is applied whole, or carried by a field of the design")
                                        : varied(name).and_then([&](Document other) { return steps.empty() ? take(std::move(other)) : blend(other, {.name = steps[1]}); });
    }

    // --- [PRESETS]

    auto today(const std::string& place, bool keeps) -> std::expected<void, Refusal> {
        const auto steps = tokens(place);
        const auto spot = step_at(document, steps);
        const auto apply = [&](Step& step) {
            std::ranges::for_each(borrowed(step.record.definition != nullptr ? &step.record : nullptr), [&](Record& held) {
                const auto usual = updated(catalog, held);
                state_changes(held, usual);
                held = keeps ? held : usual;
            });
        };
        const auto whole = [&] { return accepted().transform([&] { each_step(document, apply); }); };
        const auto one = [&] { return accepted().transform([&] { each_step(spot->step.get(), apply); }); };
        return steps.empty() ? whole() : spot && spot->used == steps.size() ? one() : refused(material_refusal_unfit, place, "is no stage or field, and only those stand on presets of their own");
    }

    // --- [WHOLE]

    auto edited(const material_edit& edit, const std::string& place) -> std::expected<void, Refusal> {
        switch (edit.kind) {
        case material_edit_kind_text:
            return text(edit, place);
        case material_edit_kind_lanes:
            return lanes(edit, place);
        case material_edit_kind_node:
            return node(edit, place);
        case material_edit_kind_control:
            return control(edit, place);
        case material_edit_kind_design:
            return design(*static_cast<const material_design*>(edit.value), place);
        case material_edit_kind_move:
            return transfer(whole_place(document, static_cast<const char*>(edit.value)), place, true);
        case material_edit_kind_copy:
            return transfer(whole_place(document, static_cast<const char*>(edit.value)), place, false);
        case material_edit_kind_variant:
            return variant(static_cast<const char*>(edit.value), place);
        case material_edit_kind_update:
            return today(place, false);
        case material_edit_kind_keep:
            return today(place, true);
        case material_edit_kind_restore:
            return restore(place);
        }
        __builtin_verbose_trap("material_edit_kind", "the kind is no enumerator");
    }

    auto apply(const material_edit& edit) -> std::expected<void, Refusal> {
        const auto place = whole_place(document, edit.place);
        const bool bare = edit.kind == material_edit_kind_update || edit.kind == material_edit_kind_keep || edit.kind == material_edit_kind_restore;
        const auto known = document.fields | std::views::keys | std::ranges::to<std::set<std::string>>();
        const auto count = [&] {
            const bool grew = document.fields.size() > known.size();
            added.append_range(document.fields | std::views::keys | std::views::filter([&](const std::string& name) { return grew && !known.contains(name); }));
        };
        return !magic_enum::enum_contains(edit.kind) ? refused(material_refusal_malformed, place, "names no kind of edit")
               : !bare && edit.value == nullptr      ? refused(material_refusal_malformed, place, "was given no value")
                                                     : edited(edit, place).transform(count);
    }
};

// --- [CHANGES]

auto differences(const glz::generic& one, const glz::generic& other, const std::string& place, std::vector<std::string>& made) -> void {
    const auto* const a = one.get_if<glz::generic::object_t>();
    const auto* const b = other.get_if<glz::generic::object_t>();
    const auto* const rows = one.get_if<glz::generic::array_t>();
    const auto* const others = other.get_if<glz::generic::array_t>();
    const glz::generic none{};
    const auto objects = [&] {
        auto keys = *a | std::views::keys | std::ranges::to<std::vector<std::string>>();
        keys.append_range(*b | std::views::keys | std::views::filter([&](const std::string& key) { return !a->contains(key); }) | std::ranges::to<std::vector<std::string>>());
        std::ranges::for_each(keys, [&](const std::string& key) {
            const auto mine = member(one, key);
            const auto theirs = member(other, key);
            differences(mine ? *mine : none, theirs ? *theirs : none, joined(place, key), made);
        });
    };
    const auto lists = [&] {
        std::ranges::for_each(std::views::indices(std::max(rows->size(), others->size())),
            [&](std::size_t index) { differences(index < rows->size() ? (*rows)[index] : none, index < others->size() ? (*others)[index] : none, indexed(place, index), made); });
    };
    const bool records = rows != nullptr && others != nullptr && std::ranges::any_of(std::views::concat(*rows, *others), [](const glz::generic& row) static { return row.is_object(); });
    const auto leaf = [&] { made.insert(made.end(), text_of(one) != text_of(other) ? 1U : 0U, place); };
    const bool keyed = a != nullptr && b != nullptr;
    keyed ? objects() : records ? lists() : leaf();
}

// --- [BOUNDARY]

auto opened(std::shared_ptr<const Catalog> catalog,
    std::shared_ptr<const void> host,
    material_design* _Nullable* _Nonnull into,
    const material_error* _Nullable* _Nullable error,
    std::invocable auto read) noexcept -> material_status {
    return answered(borrowed(error), contain([&] -> std::expected<void, Refusal> {
        return std::invoke(read).and_then([&](Document document) {
            return built(*catalog, document).transform([&](Built made) {
                *into = std::make_unique<material_design>(std::move(catalog), std::move(host), std::move(document), std::move(made)).release();
            });
        });
    }));
}

}

auto built(const Catalog& catalog, const Document& document) -> std::expected<Built, Refusal> { return Builder{.catalog = catalog, .document = document}.build(); }

auto textured(Built made, std::span<void* _Nullable const> textures) -> Built {
    auto slots = std::views::concat(made.nodes, made.fields)
                 | std::views::transform([](Node& node) static { return node.made.pictures | std::views::transform([&node](const Picture_slot& slot) { return node.made.at(slot.at); }); })
                 | std::views::join;
    std::ranges::for_each(std::views::zip(slots, textures), [](const auto& pair) static {
        const auto& [record, given] = pair;
        auto slot = got<field_picture_slot>(record);
        slot.texture = given != nullptr ? given : slot.texture;
        put(record, slot);
    });
    return made;
}

auto bound(const material_design& design, std::span<void* _Nullable const> textures, std::size_t count) -> std::expected<Built, Refusal> {
    const auto& images = design.graph.images;
    const auto shows = [](const Node& node) static {
        return each(node.made.pictures, [&](const Picture_slot& held) -> std::expected<void, Refusal> {
            const auto slot = got<field_picture_slot>(node.made.at(held.at));
            return slot.texture != nullptr ? accepted() : refused(material_refusal_absent, held.place, std::format("has no texture for \"{}\"", slot.path));
        });
    };
    return textures.size() != count || (count != 0U && count != images.size())
               ? refused(material_refusal_malformed, {}, std::format("was given {} textures for {} images", count, images.size()))
               : built(*design.catalog, design.document).transform([&](Built made) { return textured(std::move(made), textures); }).and_then([&](Built made) {
                     return each(std::views::concat(made.nodes, made.fields), shows).transform([&] { return std::move(made); });
                 });
}

auto composed(const Catalog& catalog, const Graph& graph, std::span<const material_node> given) -> std::expected<Built, Refusal> {
    const auto place_in = [](const material_node& node) static { return std::string{node.place != nullptr ? node.place : ""}; };
    const auto numbers = std::views::indices(graph.fields.size()) | std::views::transform([](std::size_t index) static { return indexed({}, index); }) | std::ranges::to<std::vector>();
    const auto names = given | std::views::transform([&](const material_node& node) {
        const auto place = place_in(node);
        const auto known = std::ranges::find(graph.fields, place, &Node::place);
        return known != graph.fields.end() ? indexed({}, static_cast<std::size_t>(known - graph.fields.begin())) : std::format("\"{}\"", place);
    }) | std::ranges::to<std::vector>();
    const Numbering numbering{
        .field = [](const Source& held, const std::string& place) static -> std::expected<std::uint32_t, Refusal> {
            const auto index = index_of(held.name);
            return index ? std::expected<std::uint32_t, Refusal>{static_cast<std::uint32_t>(*index) + 1U}
                         : refused(material_refusal_unfit, place, std::format("follows {}, no field of the design", held.name));
        },
        .surface = [](const std::string&, const std::string&) static { return std::expected<std::uint32_t, Refusal>{0U}; },
        .even =
            [&](const Source& held) {
                const auto index = index_of(held.name);
                return index && graph.fields[*index].stage == constant_field;
            },
    };
    const Importer standing{.catalog = catalog, .added = numbers};
    const Importer reader{.catalog = catalog, .added = names};
    const auto concerned = [&](const auto& pair) {
        const Node& held = std::get<0>(pair);
        const auto lists = [&](std::string_view part) {
            return holds(*catalog.record(held.stage), [=](const material_parameter& parameter) { return parameter.kind == material_parameter_kind_rows && parameter.part == part; });
        };
        return std::ranges::any_of(given, [&](const material_node& node) { return place_in(node).empty() ? lists(node.stage) : place_in(node).starts_with(held.place); });
    };
    const auto open = [&](const auto& pair) {
        const auto& [held, stated] = pair;
        return standing.step(stated, held.place).transform([&](Step step) { return Opened{.node = held, .record = std::move(step.record)}; });
    };
    const auto succeed = [&](Record& held, const material_node& node, const std::string& place) {
        const auto keep = [](const std::string&, const material_parameter&, Value& next, const Value& before) static {
            std::ranges::for_each(borrowed(std::get_if<std::vector<Control>>(&before.held)), [&](const std::vector<Control>& controls) {
                std::ranges::for_each(std::views::zip(std::get<std::vector<Control>>(next.held), controls), [](const auto& pair) static { std::get<0>(pair).followers = std::get<1>(pair).followers; });
            });
            std::ranges::for_each(borrowed(std::get_if<Picture>(&before.held)), [&](const Picture& picture) {
                auto& slot = std::get<Picture>(next.held);
                slot.texture = slot.texture != nullptr ? slot.texture : picture.texture;
            });
            return accepted();
        };
        return reader.step(node, place).and_then([&](Step next) {
            return next.record.definition != held.definition ? refused(material_refusal_unfit, place, std::format("is a {}, and a {} was given", held.definition->name, node.stage))
                                                             : each_pair(next.record, held, place, keep).transform([&] { held = std::move(next.record); });
        });
    };
    const auto give = [&](std::vector<Opened>& opened, const material_node& node) -> std::expected<void, Refusal> {
        const auto place = place_in(node);
        const auto field = std::ranges::find_if(opened, [&](const Opened& held) { return held.record.definition->role == material_role_field && held.node.get().place == place; });
        std::vector<std::pair<const material_parameter*, Value*>> lists{};
        std::ranges::for_each(opened, [&](Opened& held) {
            lists.append_range(lists_in(held.record, [&](const std::string& at, const material_parameter& parameter) {
                return place.empty() ? parameter.part == std::string_view{node.stage} : joined(held.node.get().place, at) == place;
            }));
        });
        const auto stride = catalog.record(node.stage).transform([](const Definition& part) static { return part.size; }).value_or(1UZ);
        const auto fill = [&] {
            const auto bytes = viewed(static_cast<const std::byte*>(node.record), node.size);
            return data::outcomes::traverse(std::views::indices(bytes.size() / stride), [&](std::size_t index) {
                return reader.step({.stage = node.stage, .record = bytes.subspan(index * stride).data(), .size = stride}, indexed(place, index)).transform([](Step step) static {
                    return std::move(step.record);
                });
            }).transform([&](const std::vector<Record>& rows) { std::ranges::for_each(lists, [&](const auto& held) { held.second->held = rows; }); });
        };
        const auto* const list = lists.empty() ? nullptr : lists.front().first;
        return field != opened.end() ? succeed(field->record, node, place)
               : list == nullptr
                   ? refused(material_refusal_absent, place, place.empty() ? std::format("was given rows of {}, which no list of it holds", node.stage) : "names no field and no list of the design")
               : !place.empty() && (list->flags & material_parameter_flags_supplied) == 0U ? refused(material_refusal_unfit, place, "is no list its caller supplies")
               : list->part != std::string_view{node.stage}                                ? refused(material_refusal_unfit, place, std::format("lists {}, and {} was given", list->part, node.stage))
               : node.size % stride != 0U ? refused(material_refusal_malformed, place, std::format("holds {} bytes, no whole number of {}", node.size, node.stage))
                                          : fill();
    };
    Built made{.nodes = graph.nodes, .fields = graph.fields, .formed = graph.graph.formed};
    const auto close = [&](const Opened& held) { return node_of(catalog, held.record, held.node.get().place, numbering).transform([&](Node next) { held.node.get().made = std::move(next.made); }); };
    return data::outcomes::traverse(std::views::zip(std::views::concat(made.nodes, made.fields), graph.described) | std::views::filter(concerned), open)
        .and_then([&](std::vector<Opened> opened) { return each(given, [&](const material_node& node) { return give(opened, node); }).and_then([&] { return each(opened, close); }); })
        .transform([&] { return std::move(made); });
}

}

material_design::material_design(
    std::shared_ptr<const graphics::materials::Catalog> listed, std::shared_ptr<const void> compiler, graphics::materials::Document stated, graphics::materials::Built made)
    : catalog{std::move(listed)},
      host{std::move(compiler)},
      document{std::move(stated)},
      variants{document.variants | std::views::transform([](const auto& row) static {
          return material_variant{.name = row.first.c_str(), .approved = row.second.approved ? 1U : 0U, .reserved = 0U};
      }) | std::ranges::to<std::vector>()},
      graph{std::move(made.nodes), std::move(made.fields), made.formed} {
    graph.graph.variants = variants.data();
    graph.graph.variant_count = variants.size();
}

// --- [INTERFACE]

using graphics::materials::catalog_of;
using graphics::materials::Document;
using graphics::materials::host_of;
using graphics::materials::opened;

auto material_design_read(const material_library* library, const char* text, size_t size, material_design* _Nullable* _Nonnull design, const material_error* _Nullable* _Nullable error) noexcept
    -> material_status {
    const auto catalog = catalog_of(*library);
    return opened(catalog, host_of(*library), design, error, [&] {
        const auto held = viewed(text, size);
        const std::string_view stated{held.data(), held.size()};
        const auto woven = [&] {
            return graphics::materials::weave_of(stated, std::nullopt).transform([](glz::generic stage) static {
                glz::generic::object_t whole{};
                whole["formed"] = glz::generic::array_t{std::move(stage)};
                return glz::generic(std::move(whole));
            });
        };
        Document made{};
        return (graphics::materials::is_weaving_file(stated) ? woven() : graphics::materials::parsed(stated))
            .and_then([&](const glz::generic& value) { return graphics::materials::decoded(*catalog, made, value); })
            .transform([&] { return std::move(made); });
    });
}

auto material_design_create(const material_library* library, const material_graph* graph, material_design* _Nullable* _Nonnull design, const material_error* _Nullable* _Nullable error) noexcept
    -> material_status {
    const auto catalog = catalog_of(*library);
    return opened(catalog, host_of(*library), design, error, [&] { return graphics::materials::document_of(*catalog, *graph); });
}

auto material_design_edit(
    const material_design* design, const material_edit* edits, size_t count, material_design* _Nullable* _Nonnull changed, const material_error* _Nullable* _Nullable error) noexcept
    -> material_status {
    return opened(design->catalog, design->host, changed, error, [&] {
        graphics::materials::Editor editor{.catalog = *design->catalog, .graph = design->graph, .document = design->document};
        return each(viewed(edits, count), [&](const material_edit& edit) { return editor.apply(edit); }).transform([&] { return std::move(editor.document); });
    });
}

auto material_design_lift(const material_design* design, const char* place, material_design* _Nullable* _Nonnull part, const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return opened(
        design->catalog, design->host, part, error, [&] { return graphics::materials::part_of(*design->catalog, design->document, graphics::materials::whole_place(design->document, place)); });
}

auto material_design_graph_read(const material_design* design) noexcept -> const material_graph* { return &design->graph.graph; }

auto material_design_text_read(const material_design* design) noexcept -> const char* {
    std::call_once(design->written, [&] { design->text = graphics::materials::text_of(graphics::materials::document_json(design->document)) + "\n"; });
    return design->text.c_str();
}

auto material_design_weave_read(const material_design* design, const char* place, const char* _Nullable* _Nonnull text, const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return graphics::materials::answered(borrowed(error), contain([&] -> std::expected<void, graphics::materials::Refusal> {
        const auto at = graphics::materials::whole_place(design->document, place);
        const auto weave = graphics::materials::standing(design->document, graphics::materials::tokens(at)).value_or(glz::generic{});
        return graphics::materials::weaving_file(weave, at).transform([&](std::string made) { *text = design->catalog->kept(std::move(made)); });
    }));
}

auto material_design_changes_read(const material_design* design, const material_design* other, const char* _Nullable* _Nullable places, size_t capacity) noexcept -> size_t {
    std::vector<std::string> made{};
    graphics::materials::differences(graphics::materials::document_json(design->document), graphics::materials::document_json(other->document), {}, made);
    std::ranges::transform(made | std::views::take(capacity), viewed(places, std::min(capacity, made.size())).begin(), [&](const std::string& place) { return design->catalog->kept(place); });
    return made.size();
}

auto material_design_destroy(material_design* _Nullable design) noexcept -> void { std::default_delete<material_design>{}(design); }
