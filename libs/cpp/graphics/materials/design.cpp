#include "design.hpp"

#include <glaze/json/generic.hpp>
#include <glaze/json/read.hpp>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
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

using data::outcomes::borrowed;
using data::outcomes::each;
using graphics::scheduling::contain;
using graphics::scheduling::viewed;

namespace graphics::materials {
namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array<std::string_view, 6U> design_words{"formed", "weathered", "fields", "chains", "variants", "source"};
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

struct Member {
    const material_parameter* parameter;
    std::size_t offset;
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

auto found(const glz::generic& root, std::span<const std::string> steps) -> std::optional<const glz::generic&> {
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

auto each_step(Document& held, const std::function<void(Step&)>& visit) -> void {
    each_step(held.formed, visit);
    each_step(held.weathered, visit);
    each_step(held.fields, visit);
    std::ranges::for_each(held.chains | std::views::values, [&](Chain& chain) { each_step(chain, visit); });
}

// --- [RENAMING]

auto retitle(std::string& held, const std::string& before, const std::string& after) -> void { held = held == before ? after : held; }

auto rename_key(auto& rows, const std::string& before, const std::string& after) -> void {
    auto held = rows.extract(before);
    std::ranges::for_each(borrowed(held.empty() ? nullptr : &held), [&](auto& row) {
        row.key() = after;
        rows.insert(std::move(row));
    });
}

auto rename_field(Step& step, const std::string& before, const std::string& after) -> void {
    each_source(step, [&](Source& held) { retitle(held.name, before, after); });
    const bool field = step.record.definition != nullptr && step.record.definition->role == material_role_field;
    std::ranges::for_each(std::array{&step.on, &step.with} | std::views::filter([&](const std::optional<Input>* input) { return field && input->has_value(); }),
        [&](std::optional<Input>* input) { retitle((*input)->surface, before, after); });
}

auto rename_surface(Step& step, const std::string& before, const std::string& after) -> void {
    const bool field = step.record.definition != nullptr && step.record.definition->role == material_role_field;
    std::ranges::for_each(std::array{&step.on, &step.with} | std::views::filter([&](const std::optional<Input>* input) { return !field && input->has_value(); }),
        [&](std::optional<Input>* input) { retitle((*input)->surface, before, after); });
    each_name(step.record, [&](const material_parameter& parameter, Control& control) { retitle(control.name, before, parameter.kind == material_parameter_kind_surface ? after : before); });
}

auto rename_chain(Document& document, const std::string& before, const std::string& after) -> void {
    rename_key(document.chains, before, after);
    each_step(document, [&](Step& step) { retitle(step.chain, before, after); });
}

auto rename_outer_field(Document& document, const std::string& before, const std::string& after) -> void {
    const auto rename = [&](Step& step) { rename_field(step, before, after); };
    rename_key(document.fields, before, after);
    each_step(document.formed, rename);
    each_step(document.weathered, rename);
    each_step(document.fields, rename);
    std::ranges::for_each(
        document.chains | std::views::values | std::views::filter([&](const Chain& chain) { return !chain.fields.contains(before); }), [&](Chain& chain) { each_step(chain, rename); });
}

auto renamed(Document& document, std::span<const std::string> steps, const std::string& before, const std::string& after) -> void {
    const auto chain = steps.size() > 1U && steps.front() == "chains" ? document.chains.find(steps[1]) : document.chains.end();
    const bool inside = chain != document.chains.end();
    const auto spot = step_at(document, steps);
    const auto within = [&](const std::function<void(Step&)>& visit) {
        const auto body = [&] {
            each_step(document.formed, visit);
            each_step(document.weathered, visit);
            each_step(document.fields, visit);
        };
        inside ? each_step(chain->second, visit) : body();
    };
    const auto chain_field = [&] {
        rename_key(chain->second.fields, before, after);
        each_step(chain->second, [&](Step& step) { rename_field(step, before, after); });
        each_step(document, [&](Step& step) {
            std::ranges::for_each(borrowed(step.chain == chain->first ? &step : nullptr), [&](Step& laid) {
                rename_key(laid.handed, before, after);
                retitle(laid.repeat.field, before, after);
            });
        });
    };
    const auto entry = [&] {
        std::ranges::for_each(spot, [&](const Spot& held) {
            each_name(held.step.get().record, [&](const material_parameter& parameter, Control& control) {
                const bool listed = parameter.kind == material_parameter_kind_entry && parameter.part == steps[steps.size() - 2U];
                retitle(control.name, before, listed ? after : before);
            });
        });
    };
    const auto surface = [&] { within([&](Step& step) { rename_surface(step, before, after); }); };
    const bool whole = spot && spot->used == steps.size();
    const bool drawn = whole && spot->step.get().record.definition != nullptr && spot->step.get().record.definition->role == material_role_field;
    steps.size() == 2U && steps.front() == "chains"   ? rename_chain(document, before, after)
    : steps.size() == 2U && steps.front() == "fields" ? rename_outer_field(document, before, after)
    : inside && drawn && steps.size() == 4U           ? chain_field()
    : whole                                           ? surface()
                                                      : entry();
}

// --- [DECODING]

auto chain_of(const Catalog& catalog, Chain& held, const glz::generic& value, const std::string& place, const std::string& inserted) -> std::expected<void, Refusal> {
    const Decoder stages{.catalog = catalog, .inserted = inserted};
    const Decoder fields{.catalog = catalog, .inserted = inserted, .fields_only = true};
    const auto* const object = value.get_if<glz::generic::object_t>();
    const auto key = [&](const auto& row) -> std::expected<void, Refusal> {
        const auto at = joined(place, row.first);
        return row.first == "stages"   ? stages.steps(held.stages, row.second, at)
               : row.first == "fields" ? fields.named_steps(held.fields, row.second, at)
                                       : refused(material_refusal_unknown, at, "is no part of a chain. Fits: stages, fields");
    };
    return value.is_array()    ? stages.steps(held.stages, value, joined(place, "stages"))
           : object != nullptr ? each(*object, key)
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
        return on != nullptr ? std::expected<void, Refusal>{} : refused(material_refusal_unfit, joined(place, "approved"), "is neither true nor false");
    };
    const auto edit = [&](const glz::generic& item) -> std::expected<void, Refusal> {
        const auto* const rows = item.get_if<glz::generic::object_t>();
        held.edits = rows != nullptr ? *rows : held.edits;
        return held.approved     ? refused(material_refusal_approved, place, "is approved. Clear its approved to change it")
               : rows != nullptr ? std::expected<void, Refusal>{}
                                 : refused(material_refusal_unfit, joined(place, "edits"), "is no object of places and values");
    };
    const auto key = [&](const auto& row) -> std::expected<void, Refusal> {
        const auto write = [&] {
            held.edits[row.first] = row.second;
            return std::expected<void, Refusal>{};
        };
        return row.first == "approved" ? std::expected<void, Refusal>{}
               : row.first == "edits"  ? edit(row.second)
               : held.approved         ? refused(material_refusal_approved, place, "is approved. Clear its approved to change it")
                                       : write();
    };
    return object == nullptr ? refused(material_refusal_unfit, place, "is no variant. A variant is an object with edits") : each(*object, key).and_then([&] {
        const auto approved = member(value, "approved");
        return approved ? approve(*approved) : std::expected<void, Refusal>{};
    });
}

auto decoded(const Catalog& catalog, Document& held, const glz::generic& value, const std::string& inserted = {}) -> std::expected<void, Refusal> {
    const Decoder stages{.catalog = catalog, .inserted = inserted};
    const Decoder fields{.catalog = catalog, .inserted = inserted, .fields_only = true};
    const auto* const object = value.get_if<glz::generic::object_t>();
    const auto named = [&](auto& rows, const glz::generic& stated, const std::string& place, auto write) -> std::expected<void, Refusal> {
        const auto* const items = stated.get_if<glz::generic::object_t>();
        const auto one = [&](const auto& row) -> std::expected<void, Refusal> {
            const auto at = joined(place, row.first);
            const auto known = rows.find(row.first);
            const auto erase = [&] {
                rows.erase(known);
                return std::expected<void, Refusal>{};
            };
            const auto keep = [&] {
                auto next = known != rows.end() ? known->second : typename std::remove_reference_t<decltype(rows)>::mapped_type{};
                return write(next, row.second, at).transform([&] { rows.insert_or_assign(row.first, std::move(next)); });
            };
            return !row.second.is_null() ? keep() : known != rows.end() ? erase() : refused(material_refusal_absent, at, "does not stand in the design");
        };
        return items != nullptr ? each(*items, one) : refused(material_refusal_unfit, place, "is no object of names");
    };
    const auto source = [&](const glz::generic& stated) -> std::expected<void, Refusal> {
        const auto* const text = stated.get_if<std::string>();
        held.source = text != nullptr ? *text : std::string{};
        return text != nullptr || stated.is_null() ? std::expected<void, Refusal>{} : refused(material_refusal_unfit, "source", "is no text");
    };
    const auto key = [&](const auto& row) -> std::expected<void, Refusal> {
        return row.first == "formed"      ? stages.steps(held.formed, row.second, row.first)
               : row.first == "weathered" ? stages.steps(held.weathered, row.second, row.first)
               : row.first == "fields"    ? fields.named_steps(held.fields, row.second, row.first)
               : row.first == "chains"
                   ? named(held.chains, row.second, row.first, [&](Chain& chain, const glz::generic& stated, const std::string& at) { return chain_of(catalog, chain, stated, at, inserted); })
               : row.first == "variants" ? named(held.variants, row.second, row.first, write_variant)
               : row.first == "source"
                   ? source(row.second)
                   : refused(material_refusal_unknown, row.first, "is no part of a design and names no stage or field of it. Fits: formed, weathered, fields, chains, variants, source");
    };
    return object != nullptr ? each(*object, key) : refused(material_refusal_unfit, {}, "is no object");
}

auto parsed(std::string_view text) -> std::expected<glz::generic, Refusal> {
    glz::generic made{};
    const auto fault = glz::read<glz::opts{.null_terminated = false}>(made, text);
    return fault ? refused(material_refusal_malformed, {}, std::format("is no JSON: {}", glz::format_error(fault, text))) : std::expected<glz::generic, Refusal>{std::move(made)};
}

// --- [ENCODING]

auto steps_json(const std::vector<Step>& held) -> glz::generic {
    return held | std::views::transform([](const Step& step) static { return json_of(step); }) | std::ranges::to<glz::generic::array_t>();
}

auto fields_json(const std::map<std::string, Step>& held) -> glz::generic {
    glz::generic::object_t made{};
    std::ranges::for_each(held, [&](const auto& row) { made[row.first] = json_of(row.second); });
    return made;
}

auto document_json(const Document& held) -> glz::generic {
    glz::generic::object_t made{};
    const auto chains = [&] {
        glz::generic::object_t rows{};
        std::ranges::for_each(held.chains, [&](const auto& row) {
            glz::generic::object_t chain{};
            set(chain, "fields", row.second.fields.empty() ? std::nullopt : std::optional{fields_json(row.second.fields)});
            chain["stages"] = steps_json(row.second.stages);
            rows[row.first] = glz::generic(std::move(chain));
        });
        return glz::generic(std::move(rows));
    };
    const auto variants = [&] {
        glz::generic::object_t rows{};
        std::ranges::for_each(held.variants, [&](const auto& row) {
            glz::generic::object_t variant{};
            variant["edits"] = glz::generic(row.second.edits);
            set(variant, "approved", row.second.approved ? std::optional{glz::generic(true)} : std::nullopt);
            rows[row.first] = glz::generic(std::move(variant));
        });
        return glz::generic(std::move(rows));
    };
    made["formed"] = steps_json(held.formed);
    set(made, "weathered", held.weathered.empty() ? std::nullopt : std::optional{steps_json(held.weathered)});
    set(made, "fields", held.fields.empty() ? std::nullopt : std::optional{fields_json(held.fields)});
    set(made, "chains", held.chains.empty() ? std::nullopt : std::optional{chains()});
    set(made, "variants", held.variants.empty() ? std::nullopt : std::optional{variants()});
    set(made, "source", text_json(held.source));
    return made;
}

// --- [BUILDING]

struct Builder {
    std::reference_wrapper<const Catalog> catalog;
    std::reference_wrapper<const Document> document;
    Built made{};
    std::vector<std::string> waiting{};
    std::map<std::string, Chain> shipped{};

    static auto names_of(const auto& rows) -> std::vector<std::string> { return rows | std::views::keys | std::ranges::to<std::vector<std::string>>(); }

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
        const auto offers = [&] { return offered(name, names_of(*laying.fields)); };
        return known != laying.numbers.end() ? std::expected<std::uint32_t, Refusal>{known->second}
               : given                       ? within(spot, place, [&] { return source(laying.handed->at(name), *laying.around, place); }).transform(keep)
               : own != laying.fields->end() ? within(spot, place, counted).transform(keep)
               : laying.around != nullptr    ? named(name, *laying.around, place)
                                             : refused(material_refusal_unknown, place, std::format("follows \"{}\", no field of the design. {}", name, offers()));
    }

    auto placed(const Step& step, Laying& laying, const std::string& place) -> std::expected<std::uint32_t, Refusal> {
        const auto& definition = *step.record.definition;
        const auto taken = [&](const std::optional<Input>& input, std::string_view word) -> std::expected<std::uint32_t, Refusal> {
            const auto at = joined(place, word);
            return !input                      ? std::expected<std::uint32_t, Refusal>{0U}
                   : !input->surface.empty()   ? named(input->surface, laying, at)
                   : input->steps.size() == 1U ? placed(input->steps.front(), laying, indexed(at, 0U))
                                               : refused(material_refusal_unfit, at, std::format("holds {} fields and takes one", input->steps.size()));
        };
        const auto wants = [&](std::uint32_t before, std::uint32_t second) {
            const auto given = (before != 0U ? 1U : 0U) + (second != 0U ? 1U : 0U);
            return given == definition.surfaces ? std::expected<void, Refusal>{}
                                                : refused(material_refusal_unfit, place, std::format("takes {} fields in on and with, not {}", definition.surfaces, given));
        };
        const auto kind = [&] {
            return definition.role == material_role_field ? std::expected<void, Refusal>{} : refused(material_refusal_unfit, place, std::format("is {}, no field", definition.name));
        };
        return kind().and_then([&] { return taken(step.on, "on"); }).and_then([&](std::uint32_t before) {
            return taken(step.with, "with").and_then([&](std::uint32_t second) {
                auto record = step.record;
                record.name = place.starts_with("fields.") && !place.substr(7U).contains('.') ? place.substr(7U) : std::string{};
                return wants(before, second).and_then([&] { return node_of(catalog, record, place, numbering(laying)); }).transform([&](Node node) {
                    node.before = before;
                    node.second = second;
                    made.fields.push_back(std::move(node));
                    return static_cast<std::uint32_t>(made.fields.size());
                });
            });
        });
    }

    // --- [STAGES]

    auto surface(const std::string& name, const Laying& laying, const std::string& place) -> std::expected<std::uint32_t, Refusal> {
        const auto known = laying.surfaces.find(name);
        return known != laying.surfaces.end()
                   ? std::expected<std::uint32_t, Refusal>{known->second}
                   : refused(material_refusal_unknown, place, std::format("is \"{}\", no surface an earlier stage made. {}", name, offered(name, names_of(laying.surfaces))));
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
                                                      return node_of(catalog, step.record, place, numbering(laying)).transform([&](Node node) {
                                                          node.before = before;
                                                          node.second = second;
                                                          made.nodes.push_back(std::move(node));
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
        auto names = names_of(document.get().chains);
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
                             material_refusal_unknown, joined(joined(place, "fields"), stranger->first), std::format("is no field of {}. {}", inside, offered(stranger->first, names_of(held->fields))))
                   : !counts ? refused(material_refusal_unknown,
                                   joined(joined(place, "repeat"), "field"),
                                   std::format("is \"{}\", no field_value of {}. {}", step.repeat.field, inside, offered(step.repeat.field, names_of(held->fields))))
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
            .transform([&] { return std::move(made); });
    }
};

// --- [IMPORTING]

auto document_of(const Catalog& catalog, const material_graph& graph) -> std::expected<Document, Refusal> {
    const auto nodes = viewed(graph.nodes, graph.count);
    const auto fields = viewed(graph.fields, graph.field_count);
    const auto formed = graph.formed > 0U ? graph.formed : nodes.size();
    const auto called = [](const material_node& node) static {
        const auto rows = viewed(node.entries, node.entry_count);
        const auto whole = std::ranges::find_if(rows, [](const material_entry& row) static { return *row.place == '\0' && row.name != nullptr; });
        return whole != rows.end() ? std::string{whole->name} : std::string{};
    };
    std::vector<std::string> names = nodes | std::views::transform(called) | std::ranges::to<std::vector>();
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
        const auto title = called(fields[index]);
        const auto place = joined("fields", title.empty() ? std::to_string(index + 1U) : title);
        const Importer before{.catalog = catalog, .fields = fields.first(index), .surface = name};
        const auto input = [&](std::uint32_t number, std::string_view word) {
            return before.source(number, joined(place, word)).transform([&](Source held) {
                return number == 0U ? std::optional<Input>{} : std::optional{Input{.surface = std::move(held.name), .steps = std::move(held.own)}};
            });
        };
        const auto keep = [&](Step step) {
            return input(fields[index].before, "on").and_then([&](std::optional<Input> on) {
                return input(fields[index].second, "with").and_then([&](std::optional<Input> with) {
                    step.on = std::move(on);
                    step.with = std::move(with);
                    step.record.name.clear();
                    return made.fields.emplace(title, std::move(step)).second ? std::expected<void, Refusal>{} : refused(material_refusal_repeated, place, "names an earlier field");
                });
            });
        };
        return title.empty() ? std::expected<void, Refusal>{} : before.step(fields[index], place).and_then(keep);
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
    const auto json = stated.contains("[]") ? document_json(document) : glz::generic{};
    const auto opened_at = [&](const std::string& word) {
        const auto formed = stage_place(document.formed, word, "formed");
        const auto place = formed.empty() ? stage_place(document.weathered, word, "weathered") : formed;
        const bool part = std::ranges::contains(design_words, word);
        return part || (place.empty() && !document.fields.contains(word)) ? word : place.empty() ? joined("fields", word) : place;
    };
    return std::ranges::fold_left(steps, std::string{}, [&](const std::string& held, const std::string& token) {
        const auto rows = token == "[]" ? found(json, tokens(held)) : std::nullopt;
        return held.empty() ? opened_at(token) : token == "[]" ? indexed(held, rows && rows->is_array() ? rows->get_array().size() : 0UZ) : joined(held, token);
    });
}

auto unique_name(const std::string& wanted, const auto& taken) -> std::string {
    return std::format("{}_{}", wanted, *std::ranges::find_if(std::views::iota(2U), [&](std::uint32_t count) { return !taken.contains(std::format("{}_{}", wanted, count)); }));
}

auto part_of(const Catalog& catalog, const Document& whole, const std::string& place) -> std::expected<Document, Refusal> {
    const auto steps = tokens(place);
    const auto json = document_json(whole);
    const auto held = found(json, steps);
    const bool chain = steps.size() == 2U && steps.front() == "chains";
    const bool field = steps.size() >= 2U && steps[steps.size() - 2U] == "fields";
    const auto local = steps.size() > 2U && steps.front() == "chains" ? whole.chains.find(steps[1]) : whole.chains.end();
    Document made{};
    const auto fill = [&] {
        glz::generic::object_t root{};
        glz::generic::object_t named{};
        const auto copied = [](const glz::generic& row) static { return row; };
        named[steps.back()] = *held;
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
            const bool drawn = step.record.definition != nullptr && step.record.definition->role == material_role_field;
            const auto laid = whole.chains.find(step.chain);
            each_source(step, [&](const Source& from) { want(from.name); });
            std::ranges::for_each(std::array{&step.on, &step.with}, [&](const std::optional<Input>* input) { want(drawn && *input ? (*input)->surface : std::string{}); });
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
            return joins ? refused(material_refusal_unfit, joined(place, "with"), std::format("joins \"{}\", which lies outside the part", step.with->surface)) : std::expected<void, Refusal>{};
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
                           .transform([&] { return std::move(made); });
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
        return (brings ? bring() : std::expected<void, Refusal>{}).and_then([&] { return keyed ? retitle_key(wanted, steps) : titles ? retitle_value(wanted, steps) : write(wanted, steps); });
    }

    auto write(const Change& wanted, std::span<const std::string> steps) -> std::expected<void, Refusal> {
        return decoded(catalog, document, nested(steps, wanted.value), wanted.inserts ? place_of(steps) : std::string{});
    }

    auto retitle_key(const Change& wanted, std::span<const std::string> steps) -> std::expected<void, Refusal> {
        const auto json = document_json(document);
        const auto* const after = wanted.value.get_if<std::string>();
        const auto holder = found(json, steps.first(steps.size() - 2U));
        const auto& before = steps[steps.size() - 2U];
        const bool plain = after != nullptr && !after->empty() && !after->contains('.') && !after->contains('[');
        const auto rename = [&] {
            renamed(document, steps.first(steps.size() - 1U), before, *after);
            return std::expected<void, Refusal>{};
        };
        return !holder || !member(*holder, before)           ? refused(material_refusal_absent, place_of(steps.first(steps.size() - 1U)), "does not stand in the design")
               : !plain                                      ? refused(material_refusal_unfit, wanted.place, "takes a name without a dot or bracket")
               : *after != before && member(*holder, *after) ? refused(material_refusal_repeated, wanted.place, std::format("is \"{}\", which another has", *after))
                                                             : rename();
    }

    auto retitle_value(const Change& wanted, std::span<const std::string> steps) -> std::expected<void, Refusal> {
        const auto json = document_json(document);
        const auto held = found(json, steps);
        const auto before = held && held->is_string() ? held->get_string() : std::string{};
        const auto* const after = wanted.value.get_if<std::string>();
        const auto* const changed = after != nullptr && !before.empty() && *after != before ? after : nullptr;
        return write(wanted, steps).transform([&] {
            std::ranges::for_each(borrowed(changed), [&](const std::string& title) {
                auto place = steps.first(steps.size() - 1U) | std::ranges::to<std::vector>();
                retitle(place.back(), before, title);
                renamed(document, place, before, title);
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
                   : stands              ? std::expected<void, Refusal>{}
                                         : refused(material_refusal_absent, place, "does not stand in the variant");
        };
        return held != document.variants.end() ? erase() : change({.place = place});
    }

    // --- [VALUES]

    auto text(const material_edit& edit, const std::string& place) -> std::expected<void, Refusal> {
        const auto held = viewed(static_cast<const char*>(edit.value), edit.count);
        const auto steps = tokens(place);
        const auto known = document.fields | std::views::keys | std::ranges::to<std::set<std::string>>();
        return parsed({held.data(), held.size()})
            .transform_error([&](Refusal refusal) {
                refusal.place = place;
                return refusal;
            })
            .and_then([&](const glz::generic& value) { return change({.place = place, .value = value}); })
            .transform([&] {
                std::ranges::for_each(
                    document.fields | std::views::keys | std::views::filter([&](const std::string& name) { return !known.contains(name); }), [&](const std::string& name) { added.push_back(name); });
            });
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
        const auto json = document_json(document);
        const auto held = found(json, tokens(place));
        const auto definition = catalog.get().record(given.stage);
        const bool drawn = definition && definition->role == material_role_field;
        const auto surface = surface_names();
        const auto reader = importer(surface);
        const auto taken = [&](const char* key, std::uint32_t number) -> std::expected<std::optional<glz::generic>, Refusal> {
            const auto field = [&] {
                return reader.source(number, joined(place, key)).transform([](const Source& from) static {
                    return std::optional{from.own.empty() ? glz::generic(std::string_view{from.name}) : json_of(from.own.front())};
                });
            };
            const auto called = [&] {
                const auto name = surface(number);
                const auto kept = held.and_then([&](const glz::generic& row) { return member(row, key); }).transform([](const glz::generic& row) static { return row; });
                return name.empty() ? kept : text_json(name);
            };
            return number == 0U ? std::expected<std::optional<glz::generic>, Refusal>{std::nullopt} : drawn ? field() : std::expected<std::optional<glz::generic>, Refusal>{called()};
        };
        return reader.step(given, place).and_then([&](const Step& step) {
            return taken("on", given.before).and_then([&](const std::optional<glz::generic>& on) {
                return taken("with", given.second).and_then([&](const std::optional<glz::generic>& with) {
                    auto made = json_of(step).get_object();
                    const auto known = document.fields.size();
                    set(made, "on", on);
                    set(made, "with", with);
                    return change({.place = place, .value = glz::generic(std::move(made))}).transform([&] {
                        added.insert(added.end(), document.fields.size() > known ? 1U : 0U, tokens(place).back());
                    });
                });
            });
        });
    }

    auto control(const material_edit& edit, const std::string& place) -> std::expected<void, Refusal> {
        const auto& given = *static_cast<const field_control*>(edit.value);
        return importer({}).source(given.field, joined(place, "field")).and_then([&](const Source& from) { return change({.place = place, .value = json_of(given, from)}); });
    }

    auto surface_names() const -> std::function<std::string(std::uint32_t)> {
        return [stages = viewed(graph.get().graph.nodes, graph.get().graph.count)](std::uint32_t number) {
            const auto rows = number > 0U && number <= stages.size() ? viewed(stages[number - 1U].entries, stages[number - 1U].entry_count) : std::span<const material_entry>{};
            const auto whole = std::ranges::find_if(rows, [](const material_entry& row) static { return *row.place == '\0' && row.name != nullptr; });
            return whole != rows.end() ? std::string{whole->name} : std::string{};
        };
    }

    auto importer(std::function<std::string(std::uint32_t)> surface) const -> Importer {
        return {.catalog = catalog, .fields = viewed(graph.get().graph.fields, graph.get().graph.field_count), .surface = std::move(surface), .added = added};
    }

    // --- [STAGES]

    auto listed(const std::string& place, const glz::generic& value) -> std::expected<void, Refusal> {
        const auto steps = tokens(place);
        return change({.place = place, .value = value, .inserts = !steps.empty() && index_of(steps.back()).has_value()});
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
        const auto chain_json = [](const Chain& chain) static {
            glz::generic::object_t made{};
            made["fields"] = fields_json(chain.fields);
            made["stages"] = steps_json(chain.stages);
            return glz::generic(std::move(made));
        };
        std::ranges::for_each(apart(document.fields, part.fields, [](const Step& step) static { return json_of(step); }),
            [&](const std::string& name) { rename_outer_field(part, name, unique_name(name, document.fields)); });
        std::ranges::for_each(apart(document.chains, part.chains, chain_json), [&](const std::string& name) { rename_chain(part, name, unique_name(name, document.chains)); });
        document.fields.merge(std::map{part.fields});
        document.chains.merge(std::map{part.chains});
        auto stages = steps_json(part.formed).get_array();
        stages.append_range(steps_json(part.weathered).get_array());
        const auto json = document_json(document);
        const auto held = found(json, steps);
        const auto first = steps.empty() ? std::optional<std::size_t>{} : index_of(steps.back());
        const auto count = held && held->is_array() ? held->get_array().size() : 0UZ;
        const auto list = first ? place_of(std::span{steps}.first(steps.size() - 1U)) : place;
        const auto insert = [&] { return each(std::views::indices(stages.size()), [&](std::size_t index) { return listed(indexed(list, first.value_or(count) + index), stages[index]); }); };
        return first || count > 0U ? insert() : change({.place = place, .value = glz::generic(stages)});
    }

    auto transfer(const std::string& from, const std::string& place, bool moves) -> std::expected<void, Refusal> {
        const auto json = document_json(document);
        const auto origin = tokens(from);
        const auto target = tokens(place);
        const auto held = found(json, origin);
        const auto source_index = origin.empty() ? std::optional<std::size_t>{} : index_of(origin.back());
        const auto target_index = target.empty() ? std::optional<std::size_t>{} : index_of(target.back());
        const bool shares = !origin.empty() && !target.empty() && place_of(std::span{origin}.first(origin.size() - 1U)) == place_of(std::span{target}.first(target.size() - 1U));
        const bool shifts = shares && source_index && target_index && *target_index <= *source_index;
        const bool renames = moves && shares && !source_index && !target_index;
        auto value = held ? *held : glz::generic{};
        auto* const titled = moves ? nullptr : value.get_if<glz::generic::object_t>();
        std::ranges::for_each(borrowed(titled), [](glz::generic::object_t& rows) static { rows.erase(std::string_view{"name"}); });
        const auto drop = [&] {
            const auto old = shifts ? indexed(place_of(std::span{origin}.first(origin.size() - 1U)), *source_index + 1U) : from;
            return change({.place = old});
        };
        const auto rename = [&] { return change({.place = joined(from, "name"), .value = glz::generic(std::string_view{target.back()})}); };
        return !held     ? refused(material_refusal_absent, from, "does not stand in the design")
               : renames ? rename()
                         : listed(place, value).and_then([&] { return moves ? drop() : std::expected<void, Refusal>{}; });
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
        return held == document.variants.end() ? refused(material_refusal_unknown,
                                                     joined("variants", name),
                                                     std::format("is no variant of the design. {}", offered(name, document.variants | std::views::keys | std::ranges::to<std::vector<std::string>>())))
                                               : run();
    }

    static auto carry(Record& held, const Record& other, const Source& field, const std::string& place) -> std::expected<void, Refusal> {
        return each(std::views::indices(held.values.size()), [&](std::size_t index) {
            const auto& parameter = held.definition->parameters[index];
            const auto at = joined(place, parameter.name);
            auto& own = held.values[index];
            const auto* const ends = std::get_if<std::vector<Control>>(&other.values[index].held);
            const auto* const parts = std::get_if<std::vector<Record>>(&other.values[index].held);
            const auto numbers = [&](std::vector<Control>& controls) {
                return each(std::views::indices(controls.size()), [&](std::size_t entry) -> std::expected<void, Refusal> {
                    auto& control = controls[entry];
                    const auto& end = (*ends)[entry];
                    const bool same = std::ranges::equal(control.lanes, end.lanes, [](double one, double two) static { return std::is_eq(one <=> two); });
                    const bool plain = parameter.case_count == 0U && control.followers.empty() && end.followers.empty() && control.name == end.name;
                    const auto follow = [&] {
                        const auto whole = [&](std::array<double, 4U> value, float level) { return Knot{.at = level, .value = value}; };
                        control.followers = {
                            {.source = field, .response = {.knots = {whole(control.lanes, 0.0F), whole(end.lanes, 1.0F)}, .blend = field_blend_linear}, .lane = field_lane_x, .lanes = parameter.lanes}
                        };
                        own.stated = true;
                        return std::expected<void, Refusal>{};
                    };
                    return same && control.name == end.name ? std::expected<void, Refusal>{}
                           : plain                          ? follow()
                                                            : refused(material_refusal_unfit, at, "differs from the variant by more than a number, so no field carries one into the other");
                });
            };
            const auto records = [&](std::vector<Record>& rows) {
                return rows.size() != parts->size() ? refused(material_refusal_unfit, at, std::format("holds {} entries and the variant {}", rows.size(), parts->size()))
                                                    : each(std::views::indices(rows.size()), [&](std::size_t entry) { return carry(rows[entry], (*parts)[entry], field, indexed(at, entry)); });
            };
            auto* const controls = std::get_if<std::vector<Control>>(&own.held);
            auto* const rows = std::get_if<std::vector<Record>>(&own.held);
            const auto* const mine = std::get_if<Picture>(&own.held);
            const auto* const theirs = std::get_if<Picture>(&other.values[index].held);
            return controls != nullptr                             ? numbers(*controls)
                   : rows != nullptr                               ? records(*rows)
                   : mine != nullptr && mine->path != theirs->path ? refused(material_refusal_unfit, at, "shows another picture in the variant, so no field carries one into the other")
                                                                   : std::expected<void, Refusal>{};
        });
    }

    auto blend(const Document& other, const Source& field) -> std::expected<void, Refusal> {
        const auto lists = [&](std::vector<Step>& mine, const std::vector<Step>& theirs, const std::string& place) {
            return each(std::views::indices(std::max(mine.size(), theirs.size())), [&](std::size_t index) {
                const auto at = indexed(place, index);
                const auto* const definition = index < mine.size() ? mine[index].record.definition : nullptr;
                const bool paired = index < mine.size() && index < theirs.size() && definition == theirs[index].record.definition && mine[index].chain == theirs[index].chain;
                return !paired                 ? refused(material_refusal_unfit, at, "is another stage in the variant, so no field carries one into the other")
                       : definition == nullptr ? std::expected<void, Refusal>{}
                                               : carry(mine[index].record, theirs[index].record, field, at);
            });
        };
        return lists(document.formed, other.formed, "formed").and_then([&] { return lists(document.weathered, other.weathered, "weathered"); });
    }

    auto variant(const std::string& name, const std::string& place) -> std::expected<void, Refusal> {
        const auto steps = tokens(place);
        const bool named = steps.size() == 2U && steps.front() == "fields";
        const auto take = [&](Document other) {
            document = std::move(other);
            return std::expected<void, Refusal>{};
        };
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
        const auto whole = [&] {
            each_step(document, apply);
            return std::expected<void, Refusal>{};
        };
        const auto one = [&] {
            each_step(spot->step.get(), apply);
            return std::expected<void, Refusal>{};
        };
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
        return !magic_enum::enum_contains(edit.kind) ? refused(material_refusal_malformed, place, "names no kind of edit")
               : !bare && edit.value == nullptr      ? refused(material_refusal_malformed, place, "was given no value")
                                                     : edited(edit, place);
    }
};

// --- [GIVEN]

auto member_at(const Definition& definition, std::span<const std::string> steps, std::size_t offset) -> std::optional<Member> {
    const auto& parameters = definition.parameters;
    const auto found =
        steps.empty() ? parameters.end() : std::ranges::find(parameters, std::string_view{steps.front()}, [](const material_parameter& held) static { return std::string_view{held.name}; });
    const auto deeper = [&] {
        const auto* const part = definition.parts[static_cast<std::size_t>(found - parameters.begin())];
        const auto index = found->count > 0U && steps.size() > 1U ? index_of(steps[1]) : std::nullopt;
        const auto rest = steps.subspan(index ? 2U : 1U);
        const bool inside = part != nullptr && found->kind == material_parameter_kind_part && index.value_or(0U) < std::max(1U, found->count);
        return rest.empty() ? std::optional{Member{.parameter = &*found, .offset = offset + found->offset}}
               : inside     ? member_at(*part, rest, offset + found->offset + index.value_or(0U) * part->size)
                            : std::nullopt;
    };
    return found != parameters.end() ? deeper() : std::nullopt;
}

auto succeeding(Record_bytes before, Record_bytes next) -> Record_bytes {
    const auto follow = [&](std::vector<field_control>& controls, std::vector<std::size_t>& targets) {
        std::ranges::for_each(targets | std::views::filter([](std::size_t target) static { return target != 0U; }), [&](std::size_t& target) {
            next.lists.push_back(std::move(before.lists[target - 1U]));
            target = next.lists.size();
        });
        return std::pair{std::move(controls), std::move(targets)};
    };
    std::ranges::for_each(std::views::zip(before.pictures, next.pictures), [&](const auto& pair) {
        const auto& [prior, later] = pair;
        auto slot = got<field_picture_slot>(next.at(later.at));
        slot.texture = slot.texture != nullptr ? slot.texture : got<field_picture_slot>(before.at(prior.at)).texture;
        put(next.at(later.at), slot);
    });
    std::tie(next.controls, next.control_lists) = follow(before.controls, before.control_lists);
    std::tie(next.held, next.held_lists) = follow(before.held, before.held_lists);
    next.linked();
    return next;
}

auto supply_rows(Record_bytes& held, std::size_t offset, Record_bytes rows, std::size_t count) -> void {
    const auto link = std::ranges::find_if(held.links, [&](const List_link& known) { return known.block == 0U && known.offset == offset; });
    const auto target = link != held.links.end() ? link->target : held.lists.size() + 1U;
    held.links.insert(held.links.end(), link != held.links.end() ? 0U : 1U, List_link{.block = 0U, .offset = offset, .target = target});
    held.lists.resize(std::max(held.lists.size(), target));
    held.lists[target - 1U] = std::move(rows.record);
    const auto slots = std::views::zip(held.pictures, held.texts)
                       | std::views::filter([&](const auto& pair) { return std::get<0>(pair).at.list != target; })
                       | std::ranges::to<std::vector<std::pair<Picture_slot, std::string>>>();
    held.pictures.assign_range(slots | std::views::keys);
    held.texts.assign_range(slots | std::views::values);
    std::erase_if(held.links, [&](const List_link& known) { return known.block == target; });
    const auto base = held.lists.size();
    const auto block = [&](std::size_t list) { return list == 0U ? target : base + list; };
    held.lists.append_range(rows.lists | std::views::as_rvalue);
    held.texts.append_range(rows.texts | std::views::as_rvalue);
    held.links.append_range(rows.links | std::views::transform([&](const List_link& known) { return List_link{.block = block(known.block), .offset = known.offset, .target = base + known.target}; }));
    held.pictures.append_range(
        rows.pictures | std::views::transform([&](const Picture_slot& known) { return Picture_slot{.place = known.place, .at = {.list = block(known.at.list), .offset = known.at.offset}}; }));
    put(held.at({.offset = offset + sizeof(void*)}), static_cast<std::uint32_t>(count));
    held.linked();
}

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

auto opened(std::shared_ptr<const Catalog> catalog, std::shared_ptr<const void> host, Document document) -> std::expected<std::unique_ptr<material_design>, Refusal> {
    return built(*catalog, document).transform([&](Built made) { return std::make_unique<material_design>(std::move(catalog), std::move(host), std::move(document), std::move(made)); });
}

constexpr auto kept = [](material_design* _Nullable* _Nonnull into) static { return [into](std::unique_ptr<material_design> made) { *into = made.release(); }; };

}

auto built(const Catalog& catalog, const Document& document) -> std::expected<Built, Refusal> { return Builder{.catalog = catalog, .document = document}.build(); }

auto bound(const material_design& design, std::span<void* _Nullable const> textures, std::size_t count) -> std::expected<Built, Refusal> {
    const auto place = [&](std::vector<Node>& nodes, std::size_t first) {
        auto index = first;
        return each(nodes, [&](Node& node) {
            return each(node.made.pictures, [&](const Picture_slot& held) -> std::expected<void, Refusal> {
                auto slot = got<field_picture_slot>(node.made.at(held.at));
                void* const given = index < textures.size() ? textures[index] : nullptr;
                slot.texture = given != nullptr ? given : slot.texture;
                put(node.made.at(held.at), slot);
                ++index;
                return slot.texture != nullptr ? std::expected<void, Refusal>{} : refused(material_refusal_absent, held.place, std::format("has no texture for \"{}\"", slot.path));
            });
        });
    };
    const auto& images = design.graph.images;
    return textures.size() != count || (count != 0U && count != images.size())
               ? refused(material_refusal_malformed, {}, std::format("was given {} textures for {} images", count, images.size()))
               : built(*design.catalog, design.document).and_then([&](Built made) {
                     const auto before = static_cast<std::size_t>(std::ranges::fold_left(made.nodes, 0UZ, [](std::size_t held, const Node& node) static { return held + node.made.pictures.size(); }));
                     return place(made.nodes, 0U).and_then([&] { return place(made.fields, before); }).transform([&] { return std::move(made); });
                 });
}

auto composed(const Catalog& catalog, Built made, std::span<const material_node> given) -> std::expected<Built, Refusal> {
    const auto numbers = std::views::indices(given.size()) | std::views::transform([](std::size_t index) static { return std::to_string(index + 1U); }) | std::ranges::to<std::vector>();
    const auto place_in = [](const material_node& node) static { return std::string{node.place != nullptr ? node.place : ""}; };
    const auto entry = [&](const Source& held) -> const material_node& { return given[static_cast<std::size_t>(std::ranges::find(numbers, held.name) - numbers.begin())]; };
    const Numbering numbering{
        .field = [&](const Source& held, const std::string& place) -> std::expected<std::uint32_t, Refusal> {
            const auto known = std::ranges::find(made.fields, place_in(entry(held)), &Node::place);
            return known != made.fields.end() ? std::expected<std::uint32_t, Refusal>{static_cast<std::uint32_t>(known - made.fields.begin() + 1)}
                                              : refused(material_refusal_unfit, place, std::format("follows \"{}\", no field of the design", place_in(entry(held))));
        },
        .surface = [](const std::string&, const std::string&) static { return std::expected<std::uint32_t, Refusal>{0U}; },
        .even = [&](const Source& held) { return std::string_view{entry(held).stage} == constant_field; },
    };
    const Importer reader{.catalog = catalog, .added = numbers};
    const auto replace = [&](Node& held, const material_node& node, const std::string& place) {
        return reader.step(node, place).and_then([&](const Step& step) {
            return step.record.definition->name != held.stage
                       ? refused(material_refusal_unfit, place, std::format("is a {}, and a {} was given", held.stage, node.stage))
                       : node_of(catalog, step.record, place, numbering).transform([&](Node next) { held.made = succeeding(std::move(held.made), std::move(next.made)); });
        });
    };
    const auto supply = [&](const material_node& node, const std::string& place) -> std::expected<void, Refusal> {
        const auto part = catalog.record(node.stage);
        const auto stride = part ? part->size : 1UZ;
        const auto lies = [&](const Node& held) { return place.starts_with(held.place + "."); };
        const auto owners = std::views::concat(made.nodes, made.fields) | std::views::filter(lies) | std::views::transform([](Node& held) static { return &held; }) | std::ranges::to<std::vector>();
        const auto owner = std::ranges::max_element(owners, {}, [](const Node* held) static { return held->place.size(); });
        const auto spot = owner != owners.end() ? member_at(*catalog.record((*owner)->stage), tokens(std::string_view{place}.substr((*owner)->place.size() + 1U)), 0U) : std::nullopt;
        const auto fill = [&] {
            const auto bytes = viewed(static_cast<const std::byte*>(node.record), node.size);
            return data::outcomes::traverse(std::views::indices(bytes.size() / stride), [&](std::size_t index) {
                return reader.step({.stage = node.stage, .record = bytes.subspan(index * stride).data(), .size = stride}, indexed(place, index)).transform([](Step step) static {
                    return std::move(step.record);
                });
            }).and_then([&](const std::vector<Record>& rows) {
                  return rows_of(rows, place, numbering);
              }).transform([&](Record_bytes rows) { supply_rows((*owner)->made, spot->offset, std::move(rows), bytes.size() / stride); });
        };
        return !spot ? refused(material_refusal_absent, place, "names no member of a stage or field of the design")
               : (spot->parameter->flags & material_parameter_flags_supplied) == 0U || spot->parameter->kind != material_parameter_kind_rows
                   ? refused(material_refusal_unfit, place, "is no list its caller supplies")
               : std::string_view{spot->parameter->part} != node.stage ? refused(material_refusal_unfit, place, std::format("lists {}, and {} was given", spot->parameter->part, node.stage))
               : node.size % stride != 0U                              ? refused(material_refusal_malformed, place, std::format("holds {} bytes, no whole number of {}", node.size, node.stage))
                                                                       : fill();
    };
    return each(given, [&](const material_node& node) -> std::expected<void, Refusal> {
        const auto place = place_in(node);
        const auto held = std::ranges::find(made.fields, place, &Node::place);
        return place.empty()               ? refused(material_refusal_malformed, {}, std::format("was given a {} without its place", node.stage))
               : held != made.fields.end() ? replace(*held, node, place)
                                           : supply(node, place);
    }).transform([&] { return std::move(made); });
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

using graphics::materials::answered;
using graphics::materials::catalog_of;
using graphics::materials::Document;
using graphics::materials::kept;
using graphics::materials::Refusal;

auto material_design_read(const material_library* library, const char* text, size_t size, material_design* _Nullable* _Nonnull design, const material_error* _Nullable* _Nullable error) noexcept
    -> material_status {
    return answered(borrowed(error), contain([&] -> std::expected<void, Refusal> {
        const auto held = viewed(text, size);
        const auto catalog = catalog_of(*library);
        Document made{};
        return graphics::materials::parsed({held.data(), held.size()})
            .and_then([&](const glz::generic& value) { return graphics::materials::decoded(*catalog, made, value); })
            .and_then([&] { return graphics::materials::opened(catalog, graphics::materials::host_of(*library), std::move(made)); })
            .transform(kept(design));
    }));
}

auto material_design_create(const material_library* library, const material_graph* graph, material_design* _Nullable* _Nonnull design, const material_error* _Nullable* _Nullable error) noexcept
    -> material_status {
    return answered(borrowed(error), contain([&] -> std::expected<void, Refusal> {
        const auto catalog = catalog_of(*library);
        return graphics::materials::document_of(*catalog, *graph)
            .and_then([&](Document made) { return graphics::materials::opened(catalog, graphics::materials::host_of(*library), std::move(made)); })
            .transform(kept(design));
    }));
}

auto material_design_edit(
    const material_design* design, const material_edit* edits, size_t count, material_design* _Nullable* _Nonnull changed, const material_error* _Nullable* _Nullable error) noexcept
    -> material_status {
    return answered(borrowed(error), contain([&] -> std::expected<void, Refusal> {
        graphics::materials::Editor editor{.catalog = *design->catalog, .graph = design->graph, .document = design->document};
        return each(viewed(edits, count), [&](const material_edit& edit) {
            return editor.apply(edit);
        }).and_then([&] {
              return graphics::materials::opened(design->catalog, design->host, std::move(editor.document));
          }).transform(kept(changed));
    }));
}

auto material_design_lift(const material_design* design, const char* place, material_design* _Nullable* _Nonnull part, const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return answered(borrowed(error), contain([&] -> std::expected<void, Refusal> {
        return graphics::materials::part_of(*design->catalog, design->document, graphics::materials::whole_place(design->document, place))
            .and_then([&](Document made) { return graphics::materials::opened(design->catalog, design->host, std::move(made)); })
            .transform(kept(part));
    }));
}

auto material_design_graph_read(const material_design* design) noexcept -> const material_graph* { return &design->graph.graph; }

auto material_design_text_read(const material_design* design) noexcept -> const char* {
    std::call_once(design->written, [&] { design->text = graphics::materials::text_of(graphics::materials::document_json(design->document)) + "\n"; });
    return design->text.c_str();
}

auto material_design_changes_read(const material_design* design, const material_design* other, const char* _Nullable* _Nullable places, size_t capacity) noexcept -> size_t {
    std::vector<std::string> made{};
    graphics::materials::differences(graphics::materials::document_json(design->document), graphics::materials::document_json(other->document), {}, made);
    std::ranges::transform(made | std::views::take(capacity), viewed(places, std::min(capacity, made.size())).begin(), [&](const std::string& place) { return design->catalog->kept(place); });
    return made.size();
}

auto material_design_destroy(material_design* _Nullable design) noexcept -> void { std::default_delete<material_design>{}(design); }
