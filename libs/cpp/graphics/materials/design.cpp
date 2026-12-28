#include "design.hxx"

#include <glaze/json/generic_fwd.hpp>
#include <glaze/json/read.hpp>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <compare>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <functional>
#include <iterator>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <set>
#include <span>
#include <string>
#include <string_view>
#include <tuple>
#include <type_traits>
#include <utility>
#include <vector>

#include "catalog.hxx"
#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/overloaded.hxx"
#include "data/outcomes/traversal.hxx"
#include "design.h"
#include "following.hxx"
#include "graphics/scheduling/errors.hxx"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/pictures.h"
#include "library.h"
#include "records.hxx"
#include "stage.h"
#include "textiles/weave.hxx"

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::One_of;
using data::outcomes::Overloaded;
using graphics::scheduling::contain;

namespace graphics::materials {
namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array<std::string_view, 8U> design_words{"seed", "given", "formed", "weathered", "fields", "chains", "variants", "source"};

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
    return std::ranges::fold_left(steps | std::views::reverse, std::move(value), [](glz::generic inner, const std::string& token) static { return json_object({{token, std::move(inner)}}); });
}

auto found(const glz::generic& root [[clang::lifetimebound]], std::span<const std::string> steps) -> std::optional<const glz::generic&> {
    return std::ranges::fold_left(steps, std::optional<const glz::generic&>{root}, [](std::optional<const glz::generic&> held, const std::string& token) static {
        return held.and_then([&](const glz::generic& value [[clang::lifetimebound]]) -> std::optional<const glz::generic&> {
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

auto by_number(const glz::generic& root, std::span<const std::string> steps) -> std::string {
    return std::ranges::fold_left(std::views::indices(steps.size()), std::string{}, [&](const std::string& held, std::size_t index) {
        const auto around = found(root, steps.first(index));
        const auto rows = around && around->is_array() ? std::span<const glz::generic>{around->get_array()} : std::span<const glz::generic>{};
        const auto named = std::ranges::find_if(rows, [&](const glz::generic& row) { return text_in(row, "name") == steps[index]; });
        return named != rows.end() ? indexed(held, static_cast<std::size_t>(named - rows.begin())) : joined(held, steps[index]);
    });
}

auto by_name(const glz::generic& root, std::span<const std::string> steps) -> std::vector<std::string> {
    return std::views::indices(steps.size()) | std::views::transform([&](std::size_t index) {
        const std::string name{
            found(root, steps.first(index + 1U)).transform([](const glz::generic& row [[clang::lifetimebound]]) static { return text_in(row, "name"); }).value_or(std::string_view{})
        };
        return index_of(steps[index]) && is_name(name) ? name : steps[index];
    }) | std::ranges::to<std::vector>();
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
    const auto part = [&](std::string_view key) { return member(listed, key).transform([](const glz::generic& held) static { return held; }); };
    return json_object({{"fields", part("fields")}, {"stages", part("stages")}});
}

auto write_variant(Variant& held, const glz::generic& value, const std::string& place) -> std::expected<void, Refusal> {
    const auto* const object = value.get_if<glz::generic::object_t>();
    const auto approve = [&](const glz::generic& item) -> std::expected<void, Refusal> {
        const auto* const stated = item.get_if<double>();
        const bool moment = stated != nullptr && std::isfinite(*stated) && *stated >= 0.0;
        held.approved = moment ? *stated : 0.0;
        return moment ? accepted() : refused(material_refusal_unfit, joined(place, "approved"), "is no moment. It states seconds since 1970 in UTC, and 0 clears it");
    };
    const auto edit = [&](const glz::generic& item) -> std::expected<void, Refusal> {
        const auto rows = borrowed(item.get_if<glz::generic::object_t>());
        const auto replace = [&] { return accepted().transform([&] { held.edits = *rows; }); };
        return held.is_approved() ? refused(material_refusal_approved, place, "is approved. Clear its approved to change it")
               : rows             ? replace()
                                  : refused(material_refusal_unfit, joined(place, "edits"), "is no object of places and values");
    };
    const auto key = [&](const auto& row) -> std::expected<void, Refusal> {
        const std::array openings{std::format("{}.", row.first), std::format("{}[", row.first)};
        const auto stays = [&](const auto& earlier) {
            return row.second.is_object() || std::ranges::none_of(openings, [&](const std::string& opening) { return earlier.first.starts_with(opening); });
        };
        const auto write = [&] {
            glz::generic::object_t kept{};
            std::ranges::for_each(held.edits | std::views::filter(stays), [&](const auto& earlier) { kept[earlier.first] = earlier.second; });
            kept[row.first] = row.second;
            held.edits = std::move(kept);
            return accepted();
        };
        return row.first == "approved" ? accepted()
               : row.first == "edits"  ? edit(row.second)
               : held.is_approved()    ? refused(material_refusal_approved, place, "is approved. Clear its approved to change it")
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
    const auto seed = [&](const glz::generic& stated, const std::string& at) {
        return stated.is_null() ? accepted().transform([&] { held.seed = 0U; }) : write_count(held.seed, stated, at, 0U, UINT32_MAX);
    };
    const auto given = [&](const glz::generic& stated, const std::string& at) {
        return change_named(
            held.given, stated, at, [&](std::vector<Step>& rows, const glz::generic& item, const std::string& spot) { return stages.rows(rows, spot.substr(at.size() + 1U), item, spot); });
    };
    return object == nullptr ? refused(material_refusal_unfit, {}, "is no object")
                             : read_object(*object,
                                   {},
                                   "a design and names no stage or field of it",
                                   {{.name = "seed", .read = seed},
                                       {.name = "given", .read = given},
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

auto steps_json(const std::vector<Step>& held) -> glz::generic { return json_array(held, step_json); }

auto named_json(const auto& rows, auto json) -> std::optional<glz::generic> {
    auto made = rows | std::views::transform([&](const auto& row) { return std::pair{row.first, json(row.second)}; }) | std::ranges::to<glz::generic::object_t>();
    return made.empty() ? std::nullopt : std::optional{glz::generic(std::move(made))};
}

auto rows_json(const std::vector<Step>& held) -> glz::generic {
    return json_array(held, [](const Step& row) static {
        auto made = json_of(row);
        made.get_object().erase(std::string_view{"stage"});
        return made;
    });
}

auto chain_json(const Chain& held) -> glz::generic { return json_object({{"fields", named_json(held.fields, step_json)}, {"stages", steps_json(held.stages)}}); }

auto variant_json(const Variant& held) -> glz::generic { return json_object({{"edits", held.edits}, {"approved", held.is_approved() ? std::optional{glz::generic(held.approved)} : std::nullopt}}); }

auto document_json(const Document& held) -> glz::generic {
    return json_object(
        {{"seed", held.seed != 0U ? std::optional{glz::generic(static_cast<double>(held.seed))} : std::nullopt},
            {"given", named_json(held.given, rows_json)},
            {"formed", steps_json(held.formed)},
            {"weathered", held.weathered.empty() ? std::nullopt : std::optional{steps_json(held.weathered)}},
            {"fields", named_json(held.fields, step_json)},
            {"chains", named_json(held.chains, chain_json)},
            {"variants", named_json(held.variants, variant_json)},
            {"source", text_json(held.source)}});
}

auto standing(const Document& document, std::span<const std::string> steps) -> std::optional<glz::generic> {
    return found(document_json(document), steps).transform([](const glz::generic& held) static { return held; });
}

// --- [TRAVERSAL]

template <typename Held>
auto steps_in(Held& document) -> std::vector<Placed_step<std::conditional_t<std::is_const_v<Held>, const Step, Step>>> {
    std::vector<Placed_step<std::conditional_t<std::is_const_v<Held>, const Step, Step>>> made{};
    const auto listed = [&](auto& rows, const std::string& place) {
        std::ranges::for_each(numbered(rows), [&](const auto& row) -> void {
            const auto& [index, step] = row;
            append_steps(std::back_inserter(made), step, indexed(place, index));
        });
    };
    const auto named = [&](auto& rows, const std::string& place) { std::ranges::for_each(rows, [&](auto& row) { append_steps(std::back_inserter(made), row.second, joined(place, row.first)); }); };
    std::ranges::for_each(document.given, [&](auto& row) { listed(row.second, joined("given", row.first)); });
    listed(document.formed, "formed");
    listed(document.weathered, "weathered");
    named(document.fields, "fields");
    std::ranges::for_each(document.chains, [&](auto& row) {
        const auto place = joined("chains", row.first);
        named(row.second.fields, joined(place, "fields"));
        listed(row.second.stages, joined(place, "stages"));
    });
    return made;
}

auto lies_in(std::string_view place, std::string_view around) -> bool { return place.starts_with(around) && (place.size() == around.size() || place[around.size()] == '.'); }

// --- [RENAMING]

auto rename(Document& document, std::span<const std::string> steps, const std::string& before, const std::string& after) -> void {
    const auto place = by_number(document_json(document), steps);
    const auto held = steps_in(document);
    const auto chain = steps.size() > 1U && steps.front() == "chains" ? document.chains.find(steps[1]) : document.chains.end();
    const bool inside = chain != document.chains.end();
    const auto around = inside ? joined("chains", chain->first) : std::string{};
    const bool whole = std::ranges::contains(held, place, &Placed_step<Step>::place);
    const auto title = [&](std::string& text) { std::ranges::replace(std::span{&text, 1UZ}, before, after); };
    const auto key = [&](auto& rows) {
        rows =
            rows | std::views::transform([&](auto& row) { return std::pair{row.first == before ? after : row.first, std::move(row.second)}; }) | std::ranges::to<std::remove_cvref_t<decltype(rows)>>();
    };
    const auto over = [&](auto wanted, auto visit) { std::ranges::for_each(held | std::views::filter(wanted), [&](const Placed_step<Step>& row) { visit(row.step.get()); }); };
    const auto near = [&](const Placed_step<Step>& row) { return inside ? lies_in(row.place, around) : !row.place.starts_with("chains."); };
    const auto controls = [&](Step& step, auto names) {
        std::ranges::for_each(values_in(step.record) | std::views::filter([&](const auto& row) { return names(row.parameter); }),
            [&](const auto& row) { std::ranges::for_each(row.value.get().controls | std::views::transform(&Control::name), title); });
    };
    const auto field = [&](Step& step) { std::ranges::for_each(sources_in(step, {}), [&](const auto& row) { title(row.source.get().name); }); };
    const auto surfaces = [&] {
        over(near, [&](Step& step) {
            const auto input = [&](Input& from) { title(from.surface); };
            std::ranges::for_each(step.on, input);
            std::ranges::for_each(step.with, input);
            controls(step, [](const material_parameter& parameter) static { return parameter.kind == material_parameter_kind_surface; });
        });
    };
    const auto entries = [&] {
        const auto last = std::ranges::find_last_if(held, [&](const Placed_step<Step>& row) { return lies_in(place, row.place); });
        std::ranges::for_each(last | std::views::take(1), [&](const Placed_step<Step>& row) {
            controls(row.step, [&](const material_parameter& parameter) {
                const auto list = parameter.kind == material_parameter_kind_entry ? text_of(parameter.part) : std::string_view{};
                return list.substr(list.rfind('.') + 1U) == steps[steps.size() - 2U];
            });
        });
    };
    const auto chains = [&] {
        std::ranges::for_each(held, [&](const Placed_step<Step>& row) { title(row.step.get().chain); });
        key(document.chains);
    };
    const auto fields = [&] {
        const auto hidden = [&](const Placed_step<Step>& row) {
            return std::ranges::any_of(document.chains, [&](const auto& other) { return other.second.fields.contains(before) && lies_in(row.place, joined("chains", other.first)); });
        };
        over([&](const Placed_step<Step>& row) { return !hidden(row); }, field);
        key(document.fields);
    };
    const auto chain_fields = [&] {
        over(near, field);
        over([&](const Placed_step<Step>& row) { return row.step.get().chain == chain->first; },
            [&](Step& step) {
                key(step.handed);
                title(step.repeat.field);
            });
        key(chain->second.fields);
    };
    steps.size() == 2U && steps.front() == "chains"                 ? chains()
    : steps.size() == 2U && steps.front() == "fields"               ? fields()
    : inside && whole && steps.size() == 4U && steps[2] == "fields" ? chain_fields()
    : whole                                                         ? surfaces()
                                                                    : entries();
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
            struct Visit {
                std::reference_wrapper<std::vector<std::string>> path;
                ~Visit() { path.get().pop_back(); }
            };
            waiting.push_back(key);
            const Visit visit{.path = waiting};
            return work();
        };
        return known != waiting.end() ? circle() : enter();
    }

    // --- [FIELDS]

    auto numbering(Laying& laying) -> Numbering {
        return {
            .field = [this, &laying](const Source& held, const std::string& place) { return source(held, laying, place); },
            .surface = [this, &laying](const std::string& name, const std::string& place) -> std::expected<std::uint32_t, Refusal> { return surface(name, laying, place); },
            .fields = [this] { return std::span<const Node>{made.fields}; },
            .seed = document.get().seed,
        };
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
            const auto pass = static_cast<double>(laying.pass);
            const auto value = laying.counting == name ? step.record.definition->index("value") : std::nullopt;
            std::ranges::for_each(value, [&](std::size_t index) { step.record.values[index].controls.front() = Control{.lanes = {pass, pass, pass, pass}}; });
            return placed(step, laying, spot);
        };
        const auto keep = [&](std::uint32_t number) {
            laying.numbers.emplace(name, number);
            return number;
        };
        const auto offers = [&] { return offered(name, keys_of(*laying.fields)); };
        return known != laying.numbers.end() ? std::expected<std::uint32_t, Refusal>{known->second}
               : given                       ? within(spot, place, [&] { return source(laying.handed->find(name)->second, *laying.around, place); }).transform(keep)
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
            const auto lists = [&](const auto& held) { return held.parameter.get().kind == material_parameter_kind_rows && text_of(held.parameter.get().part) == row.first; };
            std::ranges::for_each(values_in(record) | std::views::filter(lists), [&](const auto& held) {
                held.value.get().records.assign_range(row.second | std::views::transform(&Step::record));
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
        const auto spreads = [](const material_parameter& parameter) static { return (parameter.flags & material_parameter_flags_spread) != 0U; };
        const auto names_color = [&](const material_parameter& parameter, const Control& control) {
            const bool measured = parameter.kind == material_parameter_kind_color || spreads(parameter);
            const bool whole = measured && control.followers.size() == 1U && control.followers.front().lanes == parameter.lanes;
            return whole && control.followers.front().source.own.empty() && control.followers.front().response.knots.empty() && !known(control.followers.front().source.name, laying);
        };
        const auto paint = [&](const std::string& at, const material_parameter& parameter, Control& control) -> std::expected<void, Refusal> {
            const auto follower = std::exchange(control.followers, {}).front();
            const auto& name = follower.source.name;
            const auto& table = spreads(parameter) ? catalog.get().spreads : colors;
            const auto measured = table.find(name);
            const auto lay = [&] {
                const auto& lanes = measured->second;
                const double mean = std::ranges::fold_left(lanes, 0.0, std::plus{}) / static_cast<double>(lanes.size());
                std::ranges::copy(lanes | std::views::take(follower.follows && parameter.lanes > 1U ? lanes.size() : 0UZ), control.lanes.begin());
                control.lanes[0] = follower.follows && parameter.lanes == 1U ? mean : control.lanes[0];
                return accepted();
            };
            const auto offers = [&] {
                auto names = keys_of(*laying.fields);
                names.append_range(table | std::views::keys);
                return offered(name, std::move(names));
            };
            const bool varies = measured != table.end() && std::ranges::any_of(measured->second, [](double lane) static { return lane > 0.0; });
            return measured == table.end() ? refused(material_refusal_unknown, joined(place, at), std::format("is \"{}\", no field of the design and no measured color. {}", name, offers()))
                   : spreads(parameter) && !varies
                       ? refused(material_refusal_unfit, joined(place, at), std::format("is \"{}\", which was measured on one sample, so nobody knows how far it varies", name))
                       : lay();
        };
        const auto each_color = [&](const auto& held) {
            return each(held.value.get().controls, [&](Control& control) { return names_color(held.parameter, control) ? paint(held.seat.place, held.parameter, control) : accepted(); });
        };
        return each(values_in(record), each_color).transform([&] { return std::move(record); });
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

    auto chain(const std::string& name, const std::string& place) -> std::expected<std::reference_wrapper<const Chain>, Refusal> {
        const auto own = document.get().chains.find(name);
        const auto kept = shipped.find(name);
        const auto listed = catalog.get().chains.find(name);
        const auto read = [&] {
            auto& held = shipped[name];
            return chain_of(catalog, held, laid_parts(listed->second), joined("chains", name), {}).transform([&] { return std::cref(held); });
        };
        const auto offers = [&] {
            auto names = keys_of(document.get().chains);
            names.append_range(catalog.get().chains | std::views::keys);
            return offered(name, std::move(names));
        };
        return own != document.get().chains.end() ? std::expected<std::reference_wrapper<const Chain>, Refusal>{own->second}
               : kept != shipped.end()            ? std::expected<std::reference_wrapper<const Chain>, Refusal>{kept->second}
               : listed != catalog.get().chains.end()
                   ? read()
                   : refused(material_refusal_unknown, joined(place, "chain"), std::format("is \"{}\", no chain of the design or its libraries. {}", name, offers()));
    }

    auto lay(const Step& step, Laying& laying, std::uint32_t start, const std::string& place) -> std::expected<std::uint32_t, Refusal> {
        const auto inside = joined("chains", step.chain);
        return chain(step.chain, place).and_then([&](const Chain& held) {
            const auto stranger = std::ranges::find_if(step.handed, [&](const auto& row) { return !held.fields.contains(row.first); });
            const auto counted = held.fields.find(step.repeat.field);
            const auto constant = [](const Step& field) static { return field.record.definition != nullptr && field.record.definition->name == "field_value"; };
            const bool counts = step.repeat.field.empty() || (counted != held.fields.end() && constant(counted->second));
            const auto run = [&] {
                return data::outcomes::fold(std::views::indices(step.repeat.times), start, [&](std::uint32_t last, std::uint32_t pass) {
                    Laying inner{.around = &laying, .fields = &held.fields, .handed = &step.handed, .place = inside + ".", .counting = step.repeat.field, .pass = pass + 1U};
                    return stages(held.stages, inner, last, joined(inside, "stages"));
                });
            };
            return stranger != step.handed.end()
                       ? refused(
                             material_refusal_unknown, joined(joined(place, "fields"), stranger->first), std::format("is no field of {}. {}", inside, offered(stranger->first, keys_of(held.fields))))
                   : !counts ? refused(material_refusal_unknown,
                                   joined(joined(place, "repeat"), "field"),
                                   std::format("is \"{}\", no field_value of {}. {}", step.repeat.field, inside, offered(step.repeat.field, keys_of(held.fields))))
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
            const auto plain = [](const Step& step) static { return step.handed.empty() && step.repeat.field.empty(); };
            const auto laid =
                std::views::concat(document.get().formed, document.get().weathered) | std::views::filter(plain) | std::views::transform(&Step::chain) | std::ranges::to<std::set<std::string>>();
            const auto rests = [&](const std::string& name) { return !laid.contains(name); };
            return each(document.get().chains | std::views::keys | std::views::filter(rests), [&](const std::string& name) {
                Builder scratch{.catalog = catalog, .document = document};
                Laying bare{.fields = &document.get().fields};
                return scratch.lay({.chain = name}, bare, 0U, joined("chains", name)).transform([](std::uint32_t) static {});
            });
        };
        return stages(document.get().formed, root, 0U, "formed")
            .and_then([&](std::uint32_t last) {
                made.formed = last;
                made.seed = document.get().seed;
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

// --- [PARTS]

auto whole_place(const Document& document, std::string_view stated) -> std::string {
    const auto steps = tokens(stated);
    const auto stage_at = [&](const std::string& word) {
        const auto held = steps_in(document);
        const auto named = std::ranges::find_if(held, [&](const auto& row) {
            const Step& step = row.step;
            const bool stage = step.record.definition == nullptr || step.record.definition->role != material_role_field;
            return stage && step.record.name == word && (row.place.starts_with("formed") || row.place.starts_with("weathered"));
        });
        return named != held.end() ? named->place : document.fields.contains(word) ? joined("fields", word) : word;
    };
    const auto opened_at = [&](const std::string& word) { return std::ranges::contains(design_words, word) ? word : stage_at(word); };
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
    const auto stood = standing(whole, steps);
    const bool chain = steps.size() == 2U && steps.front() == "chains";
    const bool field = steps.size() >= 2U && steps[steps.size() - 2U] == "fields";
    const auto local = steps.size() > 2U && steps.front() == "chains" ? whole.chains.find(steps[1]) : whole.chains.end();
    Document made{};
    const auto fill = [&] {
        const auto part = [&](std::string_view key) { return member(*stood, key).transform([](const glz::generic& held) static { return held; }); };
        const auto rows = [&] { return stood->is_array() ? *stood : glz::generic(field ? glz::generic::array_t{} : glz::generic::array_t{*stood}); };
        made.seed = whole.seed;
        made.given = whole.given;
        return decoded(catalog,
            made,
            json_object(
                {{"formed", chain ? part("stages") : rows()},
                    {"fields",
                        field   ? std::optional{json_object({{steps.back(), *stood}})}
                        : chain ? part("fields")
                                : std::nullopt}}));
    };
    const auto gathered = [&](const Document& held) {
        auto next = held;
        const auto want = [&](const std::string& name) {
            const bool near = local != whole.chains.end() && local->second.fields.contains(name);
            const auto& fields = near ? local->second.fields : whole.fields;
            const auto known = fields.find(name);
            next.fields.insert(known, known != fields.end() ? std::next(known) : known);
        };
        std::ranges::for_each(steps_in(held), [&](const auto& row) {
            const auto laid = whole.chains.find(row.step.get().chain);
            std::ranges::for_each(sources_in(row.step.get(), {}), [&](const auto& from) { want(from.source.get().name); });
            next.chains.insert(laid, laid != whole.chains.end() ? std::next(laid) : laid);
        });
        const bool grew = next.fields.size() + next.chains.size() != held.fields.size() + held.chains.size();
        return grew ? std::optional{std::move(next)} : std::nullopt;
    };
    const auto detach = [&] -> std::expected<void, Refusal> {
        const auto own = steps_in(made) | std::views::transform([](const auto& row) static { return row.step.get().record.name; }) | std::ranges::to<std::set<std::string>>();
        return each(made.formed, [&](Step& step) -> std::expected<void, Refusal> {
            const auto inside = [&](const Input& held) { return held.surface.empty() || own.contains(held.surface) ? std::optional{held} : std::nullopt; };
            step.on = step.on.and_then(inside);
            return step.with && !step.with.and_then(inside) ? refused(material_refusal_unfit, joined(place, "with"), std::format("joins \"{}\", which lies outside the part", step.with->surface))
                                                            : accepted();
        });
    };
    const bool stands = stood && (chain || field || stood->is_array() || member(*stood, "stage") || member(*stood, "chain"));
    return !stood    ? refused(material_refusal_absent, place, "does not stand in the design")
           : !stands ? refused(material_refusal_unfit, place, "is no stage, field, chain or list of them")
                     : fill()
                           .and_then([&] {
                               made = data::outcomes::iterate(std::move(made), gathered);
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

// --- [REFERENCES]

auto renamed_place(const Document& held, const Document& next, const std::string& stated, const std::string& before, const std::string& after) -> std::string {
    const auto mine = document_json(held);
    const auto theirs = document_json(next);
    const auto words = tokens(stated);
    const auto number = [](const Document& document, const glz::generic& root, std::span<const std::string> steps) static {
        const auto place = tokens(whole_place(document, place_of(steps)));
        return found(root, place).transform([&](const glz::generic&) { return by_number(root, place); });
    };
    return place_of(std::ranges::fold_left(words, std::vector<std::string>{}, [&](std::vector<std::string> made, const std::string& word) {
        const auto stood = word == before ? number(held, mine, std::span{words}.first(made.size() + 1U)) : std::nullopt;
        made.push_back(word);
        const bool moves = stood && number(next, theirs, made) != stood;
        made.back() = !moves ? word : is_name(after) ? after : tokens(*stood).back();
        return made;
    }));
}

auto retold(const glz::generic& value, std::optional<const glz::generic&> one, std::optional<const glz::generic&> other, const std::string& before, const std::string& after) -> glz::generic {
    const auto at = [](std::optional<const glz::generic&> held, const std::string& token) static {
        return held.and_then([&](const glz::generic& row [[clang::lifetimebound]]) { return found(row, std::span{&token, 1UZ}); });
    };
    const auto told = [](std::optional<const glz::generic&> held) static {
        return held.transform([](const glz::generic& row [[clang::lifetimebound]]) static { return row.is_string() ? std::string_view{row.get_string()} : text_in(row, "field"); })
            .value_or(std::string_view{});
    };
    return value.data.visit(Overloaded{
        [&](const std::string& held) { return glz::generic(std::string_view{held == before && told(one) == before && told(other) == after ? after : held}); },
        [&](const glz::generic::array_t& held) {
            return glz::generic(numbered(held) | std::views::transform([&](const auto& row) {
                const auto& [index, item] = row;
                const auto token = indexed({}, index);
                return retold(item, at(one, token), at(other, token), before, after);
            }) | std::ranges::to<glz::generic::array_t>());
        },
        [&](const glz::generic::object_t& held) {
            return glz::generic(held | std::views::transform([&](const auto& row) {
                const bool moves = row.first == before && at(one, before) && !at(other, before) && at(other, after);
                const auto& next = moves ? after : row.first;
                return std::pair{next, retold(row.second, at(one, row.first), at(other, next), before, after)};
            }) | std::ranges::to<glz::generic::object_t>());
        },
        [&](const One_of<std::nullptr_t, bool, double> auto&) { return value; }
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
        const auto retitle = [&] { return keyed ? retitle_key(wanted, steps) : retitle_value(wanted, steps); };
        const auto followed = [&] {
            const auto earlier = document;
            return retitle().transform([&] { follow(earlier, wanted, steps); });
        };
        const bool alone = !titles || document.variants.empty() || steps.front() == "variants";
        return (brings ? bring() : accepted()).and_then([&] { return !titles ? write(wanted, steps) : alone ? retitle() : followed(); });
    }

    auto write(const Change& wanted, std::span<const std::string> steps) -> std::expected<void, Refusal> {
        return decoded(catalog, document, nested(steps, wanted.value), wanted.inserts ? by_number(document_json(document), steps) : std::string{});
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
        const auto follow = [&] {
            auto place = steps.first(steps.size() - 1U) | std::ranges::to<std::vector>();
            std::ranges::replace(place | std::views::drop(place.size() - 1U), before, *after);
            rename(document, place, before, *after);
            return accepted();
        };
        return write(wanted, steps).and_then([&] { return after != nullptr && !before.empty() && *after != before ? follow() : accepted(); });
    }

    auto renamed(const Change& wanted) const -> std::optional<Document> {
        Editor other{.catalog = catalog, .graph = graph, .document = document};
        return other.change(wanted) ? std::optional{std::move(other.document)} : std::nullopt;
    }

    auto follow(const Document& earlier, const Change& wanted, std::span<const std::string> steps) -> void {
        const auto root = document_json(earlier);
        const auto at = by_name(root, steps.first(steps.size() - 1U));
        const auto before = as<std::string>(found(root, steps)).value_or(at.back());
        const auto after = as<std::string>(std::optional<const glz::generic&>{wanted.value}).value_or(before);
        const Change named{.place = joined(place_of(at), "name"), .value = wanted.value};
        const auto told = [&](const glz::generic::object_t& edits) {
            Editor former{.catalog = catalog, .graph = graph, .document = earlier};
            former.document.variants.clear();
            glz::generic::object_t kept{};
            std::ranges::for_each(edits, [&](const auto& row) {
                const auto place = whole_place(former.document, row.first);
                const bool names = std::ranges::contains(tokens(row.first), before) || std::ranges::contains(tokens(place), before);
                const auto next = names ? former.renamed(named) : std::nullopt;
                const auto moved = [&](const std::string& stated) {
                    return next.transform([&](const Document& later) { return renamed_place(former.document, later, stated, before, after); }).value_or(stated);
                };
                const auto key = moved(row.first);
                const auto there = moved(place);
                const bool stands = former.change({.place = place, .value = row.second}).has_value();
                const auto changed = stands && text_of(row.second).contains(before) ? former.renamed(named) : std::nullopt;
                kept[key] = changed
                                .transform([&](const Document& later) {
                                    const auto mine = document_json(former.document);
                                    const auto theirs = document_json(later);
                                    return retold(row.second, found(mine, tokens(place)), found(theirs, tokens(there)), before, after);
                                })
                                .value_or(row.second);
            });
            return kept;
        };
        std::ranges::for_each(
            document.variants | std::views::values | std::views::take(index_of(before) || before == after ? 0U : document.variants.size()), [&](Variant& held) { held.edits = told(held.edits); });
    }

    auto restore(const std::string& place) -> std::expected<void, Refusal> {
        const auto steps = tokens(place);
        const bool varies = steps.size() == 3U && steps.front() == "variants" && steps[2] != "approved";
        const auto held = varies ? document.variants.find(steps[1]) : document.variants.end();
        const auto erase = [&] -> std::expected<void, Refusal> {
            auto& edits = held->second.edits;
            const auto known = edits.find(steps[2]);
            const bool stands = known != edits.end();
            edits.erase(known, stands && !held->second.is_approved() ? std::next(known) : known);
            return held->second.is_approved() ? refused(material_refusal_approved, joined("variants", steps[1]), "is approved. Clear its approved to change it")
                   : stands                   ? accepted()
                                              : refused(material_refusal_absent, place, "does not stand in the variant");
        };
        return held != document.variants.end() ? erase() : change({.place = place});
    }

    // --- [VALUES]

    auto text(const material_edit& edit, const std::string& place) -> std::expected<void, Refusal> {
        const auto held = borrowed(static_cast<const char*>(edit.value), edit.count);
        const std::string_view stated{held.data(), held.size()};
        return (is_weaving_file(stated) ? weave_of(stated, standing(document, tokens(place))) : parsed(stated))
            .transform_error([&](Refusal refusal) {
                refusal.place = place;
                return refusal;
            })
            .and_then([&](const glz::generic& value) { return change({.place = place, .value = value}); });
    }

    auto lanes(const material_edit& edit, const std::string& place) -> std::expected<void, Refusal> {
        const auto numbers = borrowed(static_cast<const double*>(edit.value), edit.count);
        const auto fixed = [&] {
            const auto value = numbers.size() == 1U ? glz::generic(numbers.front()) : json_array(numbers, [](double number) static { return glz::generic(number); });
            return json_object({{"value", value}, {"follows", false}});
        };
        return numbers.empty() ? refused(material_refusal_malformed, place, "was given no numbers") : change({.place = place, .value = fixed()});
    }

    auto node(const material_edit& edit, const std::string& place) -> std::expected<void, Refusal> {
        const auto& given = *static_cast<const material_node*>(edit.value);
        const auto held = standing(document, tokens(place));
        const auto surface = surface_names();
        const auto taken = [&](const char* key, std::uint32_t number) -> std::optional<glz::generic> {
            const auto name = surface(number);
            const auto kept = held.and_then([&](const glz::generic& row [[clang::lifetimebound]]) { return member(row, key); }).transform([](const glz::generic& row) static { return row; });
            return number == 0U ? std::nullopt : name.empty() ? kept : text_json(name);
        };
        return importer(surface).step(given, place).and_then([&](const Step& step) {
            return change({.place = place, .value = json_object({{"on", taken("on", given.before)}, {"with", taken("with", given.second)}}, json_of(step))});
        });
    }

    auto control(const material_edit& edit, const std::string& place) -> std::expected<void, Refusal> {
        const auto& given = *static_cast<const field_control*>(edit.value);
        return importer({}).source(given.field, joined(place, "field")).and_then([&](const Source& from) { return change({.place = place, .value = json_of(given, from)}); });
    }

    auto surface_names() const -> std::function<std::string(std::uint32_t)> {
        return [stages = borrowed(graph.get().graph.nodes, graph.get().graph.count)](
                   std::uint32_t number) { return number > 0U && number <= stages.size() ? name_in(stages[number - 1U]) : std::string{}; };
    }

    auto importer(std::function<std::string(std::uint32_t)> surface) const -> Importer {
        return {.catalog = catalog, .fields = borrowed(graph.get().graph.fields, graph.get().graph.field_count), .surface = std::move(surface), .added = added};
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
        const auto untitled = [](glz::generic value) static {
            std::ranges::for_each(borrowed(value.get_if<glz::generic::object_t>()), [](glz::generic::object_t& rows) static { rows.erase(std::string_view{"name"}); });
            return value;
        };
        const auto drop = [&] {
            const auto old = shifts ? indexed(place_of(std::span{origin}.first(origin.size() - 1U)), *source_index + 1U) : from;
            return change({.place = old});
        };
        const auto retitle = [&] { return change({.place = joined(from, "name"), .value = glz::generic(std::string_view{target.back()})}); };
        const auto send = [&] { return listed(place, moves ? *held : untitled(*held)).and_then([&] { return moves ? drop() : accepted(); }); };
        return !held ? refused(material_refusal_absent, from, "does not stand in the design") : renames ? retitle() : send();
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
        constexpr std::string_view stranger{"differs from the variant by more than a number, so no field carries one into the other"};
        return each(pairs_in(held, other, place), [&](const Paired_value& pair) -> std::expected<void, Refusal> {
            const material_parameter& parameter = pair.parameter;
            Value& own = pair.mine;
            const auto number = [&](const auto& ends) -> std::expected<void, Refusal> {
                const auto& [control, end] = ends;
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
                return same ? accepted() : plain ? follow() : refused(material_refusal_unfit, pair.place, stranger);
            };
            const auto compare = [&](const Value& there) {
                return own.records.size() != there.records.size()
                           ? refused(material_refusal_unfit, pair.place, std::format("holds {} entries and the variant {}", own.records.size(), there.records.size()))
                       : own.slot && !alike(parameter, own, there) ? refused(material_refusal_unfit, pair.place, stranger)
                                                                   : each(std::views::zip(own.controls, there.controls), number);
            };
            return pair.theirs ? compare(*pair.theirs) : accepted();
        });
    }

    auto blend(const Document& other, const Source& field) -> std::expected<void, Refusal> {
        const auto around = [](Step step) static {
            step.record = {};
            return text_of(json_of(step));
        };
        const auto lists = [&](std::vector<Step>& mine, const std::vector<Step>& theirs, const std::string& place) {
            return each(std::views::indices(std::max(mine.size(), theirs.size())), [&](std::size_t index) {
                const auto at = indexed(place, index);
                const auto* const definition = index < mine.size() ? mine[index].record.definition : nullptr;
                const bool paired = index < mine.size() && index < theirs.size() && definition == theirs[index].record.definition && around(mine[index]) == around(theirs[index]);
                return !paired                 ? refused(material_refusal_unfit, at, "is another stage in the variant or takes other surfaces and fields, so no field carries one into the other")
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
        const auto defined = [&](const std::string& list, const auto& mine, const auto& theirs, auto json) {
            return each(theirs, [&](const auto& row) -> std::expected<void, Refusal> {
                const auto held = mine.find(row.first);
                const bool same = held != mine.end() && text_of(json(held->second)) == text_of(json(row.second));
                return same ? accepted() : refused(material_refusal_unfit, joined(list, row.first), "is another in the variant, and a field carries the numbers of stages alone");
            });
        };
        return lists(document.formed, other.formed, "formed")
            .and_then([&] { return lists(document.weathered, other.weathered, "weathered"); })
            .and_then(given)
            .and_then([&] { return defined("fields", document.fields, other.fields, step_json); })
            .and_then([&] { return defined("chains", document.chains, other.chains, chain_json); });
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
        const auto at = by_number(document_json(document), steps);
        const auto rows = steps_in(document);
        const auto keep = [&](Step& step) { state_changes(step.record, updated(catalog, step.record)); };
        const auto renew = [&](Step& step) { step.record = updated(catalog, step.record); };
        const auto stands = [&](const Placed_step<Step>& row) { return row.step.get().record.definition != nullptr && (steps.empty() || lies_in(row.place, at)); };
        const auto apply = [&] {
            std::ranges::for_each(rows | std::views::filter(stands) | std::views::reverse, [&](const Placed_step<Step>& row) { keeps ? keep(row.step) : renew(row.step); });
            return accepted();
        };
        return steps.empty() || std::ranges::contains(rows, at, &Placed_step<Step>::place)
                   ? apply()
                   : refused(material_refusal_unfit, place, "is no stage or field, and only those stand on presets of their own");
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
    const auto* const mine = one.get_if<glz::generic::object_t>();
    const auto* const theirs = other.get_if<glz::generic::object_t>();
    const auto* const rows = one.get_if<glz::generic::array_t>();
    const auto* const others = other.get_if<glz::generic::array_t>();
    const glz::generic none{};
    const auto objects = [&] {
        auto keys = *mine | std::views::keys | std::ranges::to<std::vector<std::string>>();
        keys.append_range(*theirs | std::views::keys | std::views::filter([&](const std::string& key) { return !mine->contains(key); }) | std::ranges::to<std::vector<std::string>>());
        std::ranges::for_each(keys, [&](const std::string& key) {
            const auto before = member(one, key);
            const auto after = member(other, key);
            differences(before ? *before : none, after ? *after : none, joined(place, key), made);
        });
    };
    const auto lists = [&] {
        std::ranges::for_each(std::views::indices(std::max(rows->size(), others->size())),
            [&](std::size_t index) { differences(index < rows->size() ? (*rows)[index] : none, index < others->size() ? (*others)[index] : none, indexed(place, index), made); });
    };
    const bool records = rows != nullptr && others != nullptr && std::ranges::any_of(std::views::concat(*rows, *others), [](const glz::generic& row) static { return row.is_object(); });
    const auto leaf = [&] { made.insert(made.end(), text_of(one) != text_of(other) ? 1U : 0U, place); };
    const bool keyed = mine != nullptr && theirs != nullptr;
    keyed ? objects() : records ? lists() : leaf();
}

// --- [BOUNDARY]

auto opened(std::shared_ptr<const Catalog> catalog, std::shared_ptr<const void> host, material_design* _Nullable* _Nonnull into, void* _Nullable* _Nullable error, std::invocable auto read) noexcept
    -> scheduling_status {
    return answered(borrowed(error), contain([&] -> std::expected<void, Refusal> {
        return std::invoke(read).and_then([&](Document document) {
            return built(*catalog, document).transform([&](Built made) {
                *into = std::make_unique<material_design>(std::move(catalog), std::move(host), std::move(document), std::move(made)).release();
            });
        });
    }));
}

}

auto built(const Catalog& catalog, const Document& document) -> std::expected<Built, Refusal> {
    return Builder{.catalog = catalog, .document = document}.build().and_then([&](Built made) {
        return lowerable(catalog, made.nodes, made.fields).transform([&] { return std::move(made); }).transform_error([](scheduling::Failure held) static {
            return Refusal{std::move(held), material_refusal_unfit};
        });
    });
}

auto textured(Built made, const material_instance& instance) -> Built {
    const auto textures = data::outcomes::borrowed(instance.textures, instance.texture_count);
    auto slots = std::views::concat(made.nodes, made.fields)
                 | std::views::transform([](Node& node) static { return node.made.pictures | std::views::transform([&node](const Picture_slot& slot) { return node.made.at(slot.at); }); })
                 | std::views::join;
    std::ranges::for_each(std::views::zip(slots, textures), [](const auto& pair) static -> void {
        const auto& [record, given] = pair;
        auto slot = got<field_picture_slot>(record);
        slot.texture = given != nullptr ? given : slot.texture;
        put(record, slot);
    });
    return made;
}

auto bound(const material_design& design, const material_instance& instance) -> std::expected<Built, Refusal> {
    const auto& images = design.graph.images;
    const auto count = instance.texture_count;
    const auto shows = [](const Node& node) static {
        return each(node.made.pictures, [&](const Picture_slot& held) -> std::expected<void, Refusal> {
            const auto slot = got<field_picture_slot>(node.made.at(held.at));
            const auto path = text_of(slot.path);
            return slot.texture != nullptr
                       ? accepted()
                       : refused(material_refusal_absent, held.place, path.empty() ? std::string{"names no picture, and none was given"} : std::format("has no texture for \"{}\"", path));
        });
    };
    return count != 0U && (instance.textures == nullptr || count != images.size())
               ? refused(material_refusal_malformed, {}, std::format("was given {} textures for {} images", count, images.size()))
               : built(*design.catalog, design.document).transform([&](Built made) { return textured(std::move(made), instance); }).and_then([&](Built made) {
                     return each(std::views::concat(made.nodes, made.fields), shows).transform([&] { return std::move(made); });
                 });
}

auto composed(const Catalog& catalog, const Graph& graph, std::span<const material_node> given) -> std::expected<Built, Refusal> {
    const auto place_in = [](const material_node& node) static { return std::string{text_of(node.place)}; };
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
        .fields = [&graph] { return std::span<const Node>{graph.fields}; },
    };
    const Importer standing{.catalog = catalog, .added = numbers};
    const Importer reader{.catalog = catalog, .added = names, .seed = graph.graph.seed};
    const auto concerned = [&](const auto& pair) {
        const Node& held = std::get<0>(pair);
        const auto lists = [&](std::string_view part) {
            return holds(*catalog.record(held.stage), [=](const material_parameter& parameter) { return parameter.kind == material_parameter_kind_rows && text_of(parameter.part) == part; });
        };
        return std::ranges::any_of(given, [&](const material_node& node) { return place_in(node).empty() ? lists(node.stage) : place_in(node).starts_with(held.place); });
    };
    const auto open = [&](const auto& pair) {
        const auto& [held, stated] = pair;
        return standing.step(stated, held.place).transform([&](Step step) { return Opened{.node = held, .record = std::move(step.record)}; });
    };
    const auto succeed = [&](Record& held, const material_node& node, const std::string& place) {
        const auto keep = [](const Paired_value& pair) static {
            Value& next = pair.mine;
            std::ranges::for_each(pair.theirs, [&](const Value& before) {
                const auto adopt = [&](Picture& own) {
                    const auto texture = [&](const Picture& earlier) { own.texture = own.texture != nullptr ? own.texture : earlier.texture; };
                    std::ranges::for_each(before.slot, [&](const auto& slot) { slot.visit(Overloaded{texture, [](const One_of<Guide, Response, Source> auto&) static {}}); });
                };
                std::ranges::for_each(std::views::zip(next.controls, before.controls), [](const auto& ends) static -> void { std::get<0>(ends).followers = std::get<1>(ends).followers; });
                std::ranges::for_each(next.slot, [&](auto& slot) { slot.visit(Overloaded{adopt, [](One_of<Guide, Response, Source> auto&) static {}}); });
            });
        };
        return reader.step(node, place).and_then([&](Step next) {
            const auto take = [&] {
                std::ranges::for_each(pairs_in(next.record, held, place), keep);
                held = std::move(next.record);
                return accepted();
            };
            return next.record.definition != held.definition ? refused(material_refusal_unfit, place, std::format("is a {}, and a {} was given", held.definition->name, node.stage)) : take();
        });
    };
    const auto give = [&](std::vector<Opened>& opened, const material_node& node) -> std::expected<void, Refusal> {
        const auto place = place_in(node);
        const auto field = std::ranges::find_if(opened, [&](const Opened& held) { return held.record.definition->role == material_role_field && held.node.get().place == place; });
        std::vector<Placed_value<Record>> lists{};
        std::ranges::for_each(opened, [&](Opened& held) {
            lists.append_range(values_in(held.record) | std::views::filter([&](const auto& row) {
                const material_parameter& parameter = row.parameter;
                return parameter.kind == material_parameter_kind_rows && (place.empty() ? text_of(parameter.part) == node.stage : joined(held.node.get().place, row.seat.place) == place);
            }));
        });
        const auto stride = catalog.record(node.stage).transform([](const Definition& part) static { return part.size; }).value_or(1UZ);
        const auto fill = [&] {
            const auto bytes = borrowed(static_cast<const std::byte*>(node.record), node.size);
            return data::outcomes::traverse(std::views::indices(bytes.size() / stride), [&](std::size_t index) {
                return reader.step({.stage = node.stage, .record = bytes.subspan(index * stride).data(), .size = stride}, indexed(place, index)).transform([](Step step) static {
                    return std::move(step.record);
                });
            }).transform([&](const std::vector<Record>& rows) { std::ranges::for_each(lists, [&](const auto& held) { held.value.get().records = rows; }); });
        };
        const auto list = borrowed(lists.empty() ? nullptr : &lists.front().parameter.get());
        return field != opened.end() ? succeed(field->record, node, place)
               : !list
                   ? refused(material_refusal_absent, place, place.empty() ? std::format("was given rows of {}, which no list of it holds", node.stage) : "names no field and no list of the design")
               : !place.empty() && (list->flags & material_parameter_flags_supplied) == 0U ? refused(material_refusal_unfit, place, "is no list its caller supplies")
               : text_of(list->part) != node.stage                                         ? refused(material_refusal_unfit, place, std::format("lists {}, and {} was given", list->part, node.stage))
               : node.size % stride != 0U ? refused(material_refusal_malformed, place, std::format("holds {} bytes, no whole number of {}", node.size, node.stage))
                                          : fill();
    };
    Built made{.nodes = graph.nodes, .fields = graph.fields, .formed = graph.graph.formed, .seed = graph.graph.seed};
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
          return material_variant{.name = row.first.c_str(), .approved = row.second.approved};
      }) | std::ranges::to<std::vector>()},
      graph{std::move(made.nodes), std::move(made.fields), made.formed, made.seed} {
    graph.graph.variants = variants.data();
    graph.graph.variant_count = variants.size();
}

namespace graphics::materials {

// --- [INTERFACE]

extern "C" auto material_design_read(const material_library* library, const char* text, size_t size, material_design* _Nullable* _Nonnull design, void* _Nullable* _Nullable error) noexcept
    -> scheduling_status {
    const auto catalog = catalog_of(*library);
    return opened(catalog, host_of(*library), design, error, [&] {
        const auto held = borrowed(text, size);
        const std::string_view stated{held.data(), held.size()};
        const auto woven = [&] { return weave_of(stated, std::nullopt).transform([](const glz::generic& stage) static { return json_object({{"formed", glz::generic::array_t{stage}}}); }); };
        Document made{};
        return (is_weaving_file(stated) ? woven() : parsed(stated)).and_then([&](const glz::generic& value) { return decoded(*catalog, made, value); }).transform([&] { return std::move(made); });
    });
}

extern "C" auto material_design_edit(const material_design* design, const material_edit* edits, size_t count, material_design* _Nullable* _Nonnull changed, void* _Nullable* _Nullable error) noexcept
    -> scheduling_status {
    return opened(design->catalog, design->host, changed, error, [&] {
        Editor editor{.catalog = *design->catalog, .graph = design->graph, .document = design->document};
        return each(borrowed(edits, count), [&](const material_edit& edit) { return editor.apply(edit); }).transform([&] { return std::move(editor.document); });
    });
}

extern "C" auto material_design_lift(const material_design* design, const char* place, material_design* _Nullable* _Nonnull part, void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return opened(design->catalog, design->host, part, error, [&] { return part_of(*design->catalog, design->document, whole_place(design->document, place)); });
}

extern "C" auto material_design_graph_read(const material_design* design) noexcept -> const material_graph* { return &design->graph.graph; }

extern "C" auto material_design_text_read(const material_design* design) noexcept -> const char* {
    std::call_once(design->written, [&] { design->text = text_of(document_json(design->document)) + "\n"; });
    return design->text.c_str();
}

extern "C" auto material_design_weave_read(const material_design* design, const char* place, const char* _Nullable* _Nonnull text, void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return answered(borrowed(error), contain([&] -> std::expected<void, Refusal> {
        const auto at = whole_place(design->document, place);
        const auto weave = standing(design->document, tokens(at)).value_or(glz::generic{});
        return weaving_file(weave, at).transform([&](std::string made) { *text = design->catalog->kept(std::move(made)).c_str(); });
    }));
}

extern "C" auto material_design_changes_read(const material_design* design, const material_design* other, const char* _Nullable* _Nullable places, size_t capacity) noexcept -> size_t {
    std::vector<std::string> made{};
    differences(document_json(design->document), document_json(other->document), {}, made);
    std::ranges::for_each(
        std::views::zip(made, borrowed(places, std::min(capacity, made.size()))), [&](const auto& row) -> void { std::get<1>(row) = design->catalog->kept(std::get<0>(row)).c_str(); });
    return made.size();
}

extern "C" auto material_design_destroy(material_design* _Nullable design) noexcept -> void { std::default_delete<material_design>{}(design); }

}
