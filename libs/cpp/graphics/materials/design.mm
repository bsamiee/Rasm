#include <algorithm>
#include <cmath>
#include <limits>

#include "graphics/materials/library.hpp"

using graphics::materials::Listed;
using graphics::scheduling::Cause;
using graphics::scheduling::contain;
using graphics::scheduling::Failure;

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Varied {
    material_varying control;
    std::string path{};
    id<MTLTexture> _Nullable image{};
};

struct Stage {
    std::string stage;
    std::vector<std::byte> record;
    std::string name{};
    std::uint32_t before{};
    std::uint32_t second{};
    std::map<std::string, std::string> names{};
    std::map<std::string, std::string> bases{};
    std::vector<Varied> varied{};
    std::string place{};
};

}

struct material_design {
    material_design(const material_library& held, std::vector<Stage> made, std::size_t relieved, std::string written);

    material_design(material_design&&) = delete;

    std::reference_wrapper<const material_library> library;
    std::vector<Stage> stages;
    std::size_t formed;
    std::string text;
    graphics::materials::Graph surfaces;
    std::vector<material_image> images{};
};

namespace {

struct Refusal : Failure {
    explicit(false) Refusal(Failure held, std::string where = {})
        : Failure{std::move(held)}, place{std::move(where)} {}

    std::string place;
};

struct Field {
    std::string key;
    bool many;
    std::vector<const material_parameter*> controls{};
    std::vector<const material_member*> members{};
};

struct Spot {
    std::string path;
    std::size_t offset;
    std::size_t size;
};

struct Wanted {
    std::string path;
    std::string place;
    std::string name;
    std::size_t offset;
    material_scalar scalar;
};

struct Placed {
    std::size_t node;
    std::string on{};
    std::string shared{};
    std::vector<Placed> with{};
};

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto widest_line = 160UZ;
constexpr auto step = 4UZ;
constexpr auto most_lanes = sizeof(packed_float4) / sizeof(float);
constexpr std::array shared_lanes{std::pair{"each", std::uint32_t{material_field_lane_each}}, std::pair{"luminance", std::uint32_t{material_field_lane_luminance}}};
constexpr std::array<std::string_view, 4U> stage_keys{"stage", "name", "on", "with"};
constexpr std::array<std::string_view, 3U> design_keys{"formed", "weathered", "source"};
constexpr std::array<std::string_view, 3U> varied_keys{"least", "most", "field"};
constexpr std::array<std::string_view, 2U> base_keys{"base", "source"};
constexpr std::array<std::string_view, 1U> entry_keys{"name"};

// --- [ANSWERS] -------------------------------------------------------------------------

auto refused(const std::string& place, const std::string& reason, Cause cause = Cause::invalid) -> std::unexpected<Refusal> {
    return std::unexpected{Refusal{{.cause = cause, .message = std::format("{} {}", place.empty() ? "the design" : place, reason)}, place}};
}

template <std::ranges::input_range Items, typename Step>
auto every(Items&& items, Step made) -> std::expected<void, Refusal> {
    std::expected<void, Refusal> held{};
    const bool whole = std::ranges::all_of(std::forward<Items>(items), [&](auto&& item) -> bool {
        held = std::invoke(made, std::forward<decltype(item)>(item));
        return held.has_value();
    });
    return whole ? std::expected<void, Refusal>{} : held;
}

auto answered(const material_error* _Nullable* _Nullable error, std::expected<void, Refusal> outcome) noexcept -> material_status {
    const auto status = graphics::materials::answered(nullptr, outcome ? std::expected<void, Failure>{} : graphics::scheduling::failure(outcome.error().cause, {}));
    std::ranges::for_each(graphics::scheduling::target_of(error), [&](const material_error* _Nullable& into) {
        into = outcome ? nullptr : new(std::nothrow) material_error{.status = status, .message = std::exchange(outcome.error().message, {}), .place = std::exchange(outcome.error().place, {})};
    });
    return status;
}

// --- [JSON] ----------------------------------------------------------------------------

template <typename Kind>
auto as(id _Nullable value) -> Kind* _Nullable {
    NSObject* const held = value;
    return [held isKindOfClass:[Kind class]] ? static_cast<Kind*>(value) : nil;
}

auto key_of(std::string_view text) -> NSString* { return [[NSString alloc] initWithBytes:text.data() length:text.size() encoding:NSUTF8StringEncoding]; }

auto text_of(NSString* _Nullable held) -> std::string { return std::string{graphics::scheduling::text(held)}; }

auto quoted(const std::string& text) -> std::string {
    NSData* const made = [NSJSONSerialization dataWithJSONObject:key_of(text) options:NSJSONWritingFragmentsAllowed | NSJSONWritingWithoutEscapingSlashes error:nil];
    return text_of([[NSString alloc] initWithData:made encoding:NSUTF8StringEncoding]);
}

auto shown(id value) -> std::string {
    NSData* const made = [NSJSONSerialization dataWithJSONObject:value options:NSJSONWritingFragmentsAllowed | NSJSONWritingWithoutEscapingSlashes error:nil];
    return text_of([[NSString alloc] initWithData:made encoding:NSUTF8StringEncoding]);
}

auto parsed(std::string_view text) -> std::expected<id, Refusal> {
    NSError* error = nil;
    NSData* const held = [NSData dataWithBytes:text.data() length:text.size()];
    const id made = [NSJSONSerialization JSONObjectWithData:held options:NSJSONReadingFragmentsAllowed | NSJSONReadingMutableContainers error:&error];
    return made != nil ? std::expected<id, Refusal>{made} : refused({}, std::format("is no JSON: {}", graphics::scheduling::text(error.localizedDescription)));
}

auto without(NSDictionary<NSString*, id>* held, std::span<const std::string_view> keys) -> NSDictionary<NSString*, id>* {
    NSMutableDictionary<NSString*, id>* const kept = [held mutableCopy];
    std::ranges::for_each(keys, [kept](std::string_view key) { [kept removeObjectForKey:key_of(key)]; });
    return kept;
}

auto pairs(NSDictionary<NSString*, id>* held) -> std::vector<std::pair<std::string, id>> {
    NSArray<NSString*>* const keys = [held.allKeys sortedArrayUsingSelector:@selector(compare:)];
    return std::views::indices(keys.count) | std::views::transform([=](NSUInteger index) { return std::pair{text_of(keys[index]), held[keys[index]]}; }) | std::ranges::to<std::vector>();
}

auto written(float value) -> std::string { return std::format("{}", value + 0.0F); }

// --- [PLACES] --------------------------------------------------------------------------

auto joined(const std::string& path, const std::string& key) -> std::string { return path.empty() ? key : key.starts_with('[') ? path + key : std::format("{}.{}", path, key); }

auto inside(std::string_view path, std::string_view part) -> bool {
    return part.empty() ? !path.empty() : path.size() > part.size() && path.starts_with(part) && (path[part.size()] == '.' || path[part.size()] == '[');
}

auto rebased(const std::map<std::string, std::string>& held, const std::string& from, const std::string& into) -> std::map<std::string, std::string> {
    return held | std::views::filter([&](const auto& row) { return inside(row.first, from); }) | std::views::transform([&](const auto& row) {
        return std::pair{joined(into, row.first.substr(from.empty() ? 0U : from.size() + (row.first[from.size()] == '.' ? 1U : 0U))), row.second};
    }) | std::ranges::to<std::map<std::string, std::string>>();
}

auto fields_of(const Listed& listed) -> std::vector<Field> {
    std::vector<std::pair<std::uint32_t, Field>> made{};
    const auto keep = [&](std::string_view path, std::uint32_t offset, auto add) {
        const std::string key{path.substr(0U, path.find('['))};
        const auto found = std::ranges::find(made, key, [](const auto& row) static { return row.second.key; });
        auto& field = found != made.end() ? found->second : made.emplace_back(offset, Field{.key = key, .many = path.ends_with(']')}).second;
        add(field);
    };
    const auto own = std::views::filter([](const auto& held) static { return !std::string_view{held.path}.contains('.'); });
    std::ranges::for_each(listed.parameters | own, [&](const material_parameter& control) { keep(control.path, control.offset, [&](Field& field) { field.controls.push_back(&control); }); });
    std::ranges::for_each(listed.members | own, [&](const material_member& member) { keep(member.path, member.offset, [&](Field& field) { field.members.push_back(&member); }); });
    std::ranges::stable_sort(made, {}, &std::pair<std::uint32_t, Field>::first);
    return made | std::views::transform(&std::pair<std::uint32_t, Field>::second) | std::ranges::to<std::vector>();
}

auto place_of(const Stage& stage, std::string_view path) -> std::string {
    const auto parts = path | std::views::split('.') | std::ranges::to<std::vector<std::string>>();
    return std::ranges::fold_left(parts, std::pair<std::string, std::string>{}, [&](const auto& held, const std::string& part) {
        const auto real = joined(held.first, part);
        const auto named = stage.names.find(real);
        const auto list = named != stage.names.end() ? joined(held.second, part.substr(0U, part.find('['))) : std::string{};
        return std::pair{real, named != stage.names.end() ? joined(list, named->second) : joined(held.second, part)};
    }).second;
}

// --- [READING] -------------------------------------------------------------------------

struct Reader {
    std::reference_wrapper<const material_library> library;
    Stage stage;
    std::reference_wrapper<const Listed> whole;
    std::vector<Wanted> wanted{};

    // --- [SPOTS]

    auto clear(const Spot& spot) -> void {
        std::ranges::fill(std::span{stage.record}.subspan(spot.offset, spot.size), std::byte{});
        release(spot);
        std::erase_if(stage.names, [&](const auto& row) { return inside(row.first, spot.path); });
        std::erase_if(stage.bases, [&](const auto& row) { return row.first == spot.path || inside(row.first, spot.path); });
    }

    auto release(const Spot& spot) -> void {
        std::erase_if(stage.varied, [&](const Varied& held) { return held.control.offset < spot.offset + spot.size && spot.offset < held.control.offset + held.control.lanes * sizeof(float); });
    }

    auto size_of(const material_member& member) const -> std::size_t { return library.get().record(member.part)->size; }

    // --- [BASES]

    auto stand(const Listed& part, const Spot& spot, const std::string& place, id named) -> std::expected<void, Refusal> {
        auto* const text = as<NSString>(named);
        const auto name = text_of(text);
        const auto* const found = text != nil ? part.preset(name) : nullptr;
        const auto known = [&] {
            return part.presets
                   | std::views::transform([](const material_preset& held) static { return std::string_view{held.name}; })
                   | std::views::join_with(std::string_view{", "})
                   | std::ranges::to<std::string>();
        };
        const auto copy = [&]() -> std::expected<void, Refusal> {
            clear(spot);
            std::ranges::copy(graphics::materials::viewed(static_cast<const std::byte*>(found->record), part.size), std::span{stage.record}.subspan(spot.offset).begin());
            stage.names.merge(rebased(graphics::materials::named(found->entries, found->entry_count), {}, spot.path));
            stage.bases.insert_or_assign(spot.path, name);
            return {};
        };
        return found != nullptr ? copy() : refused(place, std::format("stands on {}, no preset of {}, which has {}", shown(named), part.name, known()));
    }

    auto restore(const Spot& spot, const std::string& place) -> std::expected<void, Refusal> {
        const auto around =
            stage.bases | std::views::filter([&](const auto& row) { return row.first == spot.path || inside(spot.path, row.first); }) | std::views::keys | std::ranges::to<std::vector>();
        const auto returned = [&]() -> std::expected<void, Refusal> {
            const auto& nearest = *std::ranges::max_element(around, {}, &std::string::size);
            const auto name = stage.bases.at(nearest);
            const auto member = std::ranges::find(whole.get().members, nearest, [](const material_member& held) static { return std::string{held.path}; });
            const auto& part = nearest.empty() ? whole.get() : *library.get().record(member->part);
            const auto offset = nearest.empty() ? 0UZ : std::size_t{member->offset};
            const auto* const preset = part.preset(name);
            const bool own = nearest == spot.path;
            const auto names = rebased(graphics::materials::named(preset->entries, preset->entry_count), {}, nearest);
            clear(spot);
            std::ranges::copy(
                graphics::materials::viewed(static_cast<const std::byte*>(preset->record), part.size).subspan(spot.offset - offset, spot.size), std::span{stage.record}.subspan(spot.offset).begin());
            stage.names.merge(rebased(names, spot.path, spot.path));
            stage.bases.merge(own ? std::map<std::string, std::string>{{spot.path, name}} : std::map<std::string, std::string>{});
            return {};
        };
        return around.empty() ? refused(place, "stands on no preset to return to") : returned();
    }

    // --- [NUMBERS]

    static auto number(id _Nullable value, const std::string& place, material_scalar scalar) -> std::expected<double, Refusal> {
        auto* const held = as<NSNumber>(value);
        const auto stated = held.doubleValue;
        const auto [least, most] = scalar == material_scalar_int32
                                       ? std::pair{static_cast<double>(std::numeric_limits<std::int32_t>::lowest()), static_cast<double>(std::numeric_limits<std::int32_t>::max())}
                                   : scalar == material_scalar_uint16 ? std::pair{0.0, static_cast<double>(std::numeric_limits<std::uint16_t>::max())}
                                   : scalar == material_scalar_uint8  ? std::pair{0.0, static_cast<double>(std::numeric_limits<std::uint8_t>::max())}
                                                                      : std::pair{0.0, static_cast<double>(std::numeric_limits<std::uint32_t>::max())};
        const bool real = scalar == material_scalar_float32;
        return held == nil                                                             ? refused(place, std::format("is {}, no number", value != nil ? shown(value) : "missing"))
               : real && std::fabs(stated) > double{std::numeric_limits<float>::max()} ? refused(place, std::format("is {}, more than a float holds", stated))
               : !real && (std::is_neq(std::trunc(stated) <=> stated) || stated < least || stated > most)
                   ? refused(place, std::format("is {}, no whole number from {:.0f} to {:.0f}", stated, least, most))
                   : std::expected<double, Refusal>{stated};
    }

    static auto lanes_of(id _Nullable value, const std::string& place, std::size_t lanes) -> std::expected<packed_float4, Refusal> {
        auto* const list = as<NSArray>(value);
        const std::array single{value};
        NSArray* const row = lanes == 1U && value != nil ? [NSArray arrayWithObjects:single.data() count:1U] : list;
        std::array<float, most_lanes> made{};
        const auto read = [&] {
            return every(std::views::indices(lanes), [&](std::size_t lane) {
                return number(row[lane], lanes == 1U ? place : std::format("{}[{}]", place, lane), material_scalar_float32).transform([&](double held) { made[lane] = static_cast<float>(held); });
            });
        };
        return (row.count != lanes ? refused(place, std::format("needs {} numbers, not {}", lanes, value != nil ? shown(value) : "none")) : read()).transform([&] {
            return packed_float4{made[0], made[1], made[2], made[3]};
        });
    }

    // --- [CONTROLS]

    auto field(NSDictionary<NSString*, id>* stated, const std::string& place, Varied& made) const -> std::expected<void, Refusal> {
        auto& held = made.control.field;
        const auto real = [&](id value, const std::string& at, float& into) { return number(value, at, material_scalar_float32).transform([&](double found) { into = static_cast<float>(found); }); };
        const auto count = [&](id value, const std::string& at, std::uint32_t& into) {
            return number(value, at, material_scalar_uint32).transform([&](double found) { into = static_cast<std::uint32_t>(found); });
        };
        const auto kinds = library.get().cases.find("material_field_kind");
        const auto kind = [&](id value, const std::string& at) -> std::expected<void, Refusal> {
            const auto found = kinds->second.find(text_of(as<NSString>(value)));
            held.kind = found != kinds->second.end() ? static_cast<material_field_kind>(found->second) : held.kind;
            return found != kinds->second.end() ? std::expected<void, Refusal>{} : refused(at, std::format("is {}, no kind of field", shown(value)));
        };
        const auto property = [&](id value, const std::string& at) -> std::expected<void, Refusal> {
            const auto found = std::ranges::find(library.get().channels, text_of(as<NSString>(value)), [](const material_channel& channel) static { return std::string{channel.name}; });
            held.property = found != library.get().channels.end() ? found->property : held.property;
            return found != library.get().channels.end() ? std::expected<void, Refusal>{} : refused(at, std::format("is {}, no property of a surface", shown(value)));
        };
        const auto lane = [&](id value, const std::string& at) {
            const auto* const found = std::ranges::find(shared_lanes, text_of(as<NSString>(value)), [](const auto& row) static { return std::string{row.first}; });
            held.lane = found != shared_lanes.end() ? found->second : held.lane;
            return found != shared_lanes.end() ? std::expected<void, Refusal>{} : count(value, at, held.lane);
        };
        const auto image = [&](id value, const std::string& at) -> std::expected<void, Refusal> {
            auto* const path = as<NSString>(value);
            made.path = text_of(path);
            return path != nil ? std::expected<void, Refusal>{} : refused(at, std::format("is {}, no path", shown(value)));
        };
        const auto curve = [&](id value, const std::string& at) -> std::expected<void, Refusal> {
            auto* const list = as<NSArray>(value);
            const auto knots = std::span{held.curve.knots};
            const auto knot = [&](std::size_t index) {
                const auto spot = std::format("{}[{}]", at, index);
                return lanes_of(list[index], spot, 2U).and_then([&](packed_float4 found) -> std::expected<void, Refusal> {
                    const auto before = index > 0U ? knots[index - 1U].share : 0.0F;
                    const bool rising = found.x >= before && found.x <= 1.0F && found.y >= 0.0F && found.y <= 1.0F;
                    knots[index] = {.share = found.x, .taken = found.y};
                    return rising ? std::expected<void, Refusal>{} : refused(spot, std::format("is {}, no point from [{}, 0] to [1, 1]", shown(list[index]), written(before)));
                });
            };
            held.curve.count = static_cast<std::uint32_t>(list.count);
            return list.count < 2U || list.count > knots.size() ? refused(at, std::format("needs 2 to {} points, not {}", knots.size(), shown(value)))
                                                                : every(std::views::indices(std::size_t{list.count}), knot);
        };
        return every(pairs(stated), [&](const std::pair<std::string, id>& row) {
            const auto& [key, value] = row;
            const auto at = joined(place, key);
            return key == "kind"       ? kind(value, at)
                   : key == "image"    ? image(value, at)
                   : key == "property" ? property(value, at)
                   : key == "lane"     ? lane(value, at)
                   : key == "radius"   ? real(value, at, held.radius)
                   : key == "scale"    ? real(value, at, held.scale)
                   : key == "least"    ? real(value, at, held.least)
                   : key == "most"     ? real(value, at, held.most)
                   : key == "octaves"  ? count(value, at, held.octaves)
                   : key == "seed"     ? count(value, at, held.seed)
                   : key == "curve"    ? curve(value, at)
                   : key == "offset"   ? lanes_of(value, at, 3U).transform([&](packed_float4 found) { held.offset = {.x = found.x, .y = found.y, .z = found.z}; })
                                       : refused(at, "is no value of a field");
        });
    }

    auto vary(NSDictionary<NSString*, id>* stated, const material_parameter& control, const Spot& spot, const std::string& place) -> std::expected<void, Refusal> {
        const auto lanes = spot.size / sizeof(float);
        NSDictionary<NSString*, id>* const law = as<NSDictionary>(stated[@"field"]);
        Varied made{.control = {.offset = static_cast<std::uint32_t>(spot.offset), .lanes = static_cast<std::uint32_t>(lanes), .scalar = control.scalar}};
        const auto keep = [&] {
            std::ranges::for_each(std::views::indices(lanes),
                [&](std::size_t lane) { graphics::materials::store(std::span{stage.record}.subspan(spot.offset + lane * sizeof(float)), control.scalar, double{made.control.least[lane]}); });
            stage.varied.push_back(made);
        };
        return law == nil                                                          ? refused(joined(place, "field"), "is no object")
               : control.case_count > 0U || control.scalar > material_scalar_int32 ? refused(place, "is a choice, which no field can vary")
               : without(stated, varied_keys).count > 0U                           ? refused(place, "takes least, most and field where it varies")
                                                                                   : lanes_of(stated[@"least"], joined(place, "least"), lanes)
                                                                                         .and_then([&](packed_float4 least) {
                                                                   made.control.least = least;
                                                                   return lanes_of(stated[@"most"], joined(place, "most"), lanes);
                                                                                         })
                                                                                         .and_then([&](packed_float4 most) {
                                                                   made.control.most = most;
                                                                   return field(law, joined(place, "field"), made);
                                                                                         })
                                                                                         .transform(keep);
    }

    auto choose(const material_parameter& control, const Spot& spot, const std::string& place, NSString* name) -> std::expected<void, Refusal> {
        const auto index = static_cast<std::size_t>(std::ranges::distance(whole_controls(control).data(), &control));
        const auto prefix = owner(control).enumerations[index] + "_";
        const auto cases = graphics::materials::viewed(control.cases, control.case_count);
        const auto found = std::ranges::find(cases, prefix + text_of(name), [](const material_case& held) static { return std::string{held.name}; });
        const auto known = [&] {
            return cases
                   | std::views::transform([&](const material_case& held) { return std::string_view{held.name}.substr(prefix.size()); })
                   | std::views::join_with(std::string_view{", "})
                   | std::ranges::to<std::string>();
        };
        const auto entry = [&]() -> std::expected<void, Refusal> {
            wanted.push_back({.path = spot.path, .place = place, .name = text_of(name), .offset = spot.offset, .scalar = control.scalar});
            return {};
        };
        const auto chosen = [&]() -> std::expected<void, Refusal> {
            graphics::materials::store(std::span{stage.record}.subspan(spot.offset), control.scalar, static_cast<double>(found->value));
            return {};
        };
        return control.case_count == 0U && control.scalar != material_scalar_float32 ? entry()
               : found != cases.end()
                   ? chosen()
                   : refused(place, control.case_count > 0U ? std::format("is {}, none of {}", quoted(text_of(name)), known()) : std::format("is {}, no number", quoted(text_of(name))));
    }

    auto owner(const material_parameter& control) const -> const Listed& {
        const auto holds = [&](const auto& listed) { return !listed->parameters.empty() && &control >= listed->parameters.data() && &control <= &listed->parameters.back(); };
        const auto found = std::ranges::find_if(library.get().components, holds);
        return found != library.get().components.end() ? **found : **std::ranges::find_if(library.get().listings, holds);
    }

    auto whole_controls(const material_parameter& control) const -> std::span<const material_parameter> { return owner(control).parameters; }

    auto set(const material_parameter& control, const Spot& spot, const std::string& place, id value) -> std::expected<void, Refusal> {
        const auto size = graphics::materials::scalar_size(control.scalar);
        const auto lanes = spot.size / size;
        NSDictionary<NSString*, id>* const law = as<NSDictionary>(value);
        NSArray* const row = lanes > 1U ? as<NSArray>(value) : nil;
        const auto each_lane = [&] {
            return every(std::views::indices(std::size_t{row.count}), [&](std::size_t lane) {
                return set(control, {.path = std::format("{}[{}]", spot.path, lane), .offset = spot.offset + lane * size, .size = size}, std::format("{}[{}]", place, lane), row[lane]);
            });
        };
        const auto fixed = [&]() -> std::expected<void, Refusal> {
            return number(value, place, control.scalar).transform([&](double held) { graphics::materials::store(std::span{stage.record}.subspan(spot.offset), control.scalar, held); });
        };
        release(spot);
        return value == NSNull.null ? restore(spot, place)
               : law != nil         ? vary(law, control, spot, place)
               : row != nil ? row.count == lanes || (control.color != 0U && row.count + 1U == lanes) ? each_lane() : refused(place, std::format("needs {} numbers, not {}", lanes, shown(value)))
               : lanes > 1U ? refused(place, std::format("needs {} numbers, not {}", lanes, shown(value)))
               : as<NSString>(value) != nil ? choose(control, spot, place, value)
                                            : fixed();
    }

    // --- [RECORDS]

    auto carry(const Stage& from, const Spot& source, const Spot& into) -> void {
        std::ranges::copy(std::span{from.record}.subspan(source.offset, source.size), std::span{stage.record}.subspan(into.offset).begin());
        stage.names.merge(rebased(from.names, source.path, into.path));
        stage.bases.merge(rebased(from.bases, source.path, into.path));
        const auto own = std::views::filter([&](const auto& row) { return row.first == source.path; });
        const auto held_there = std::views::filter([&](const Varied& held) { return held.control.offset >= source.offset && held.control.offset < source.offset + source.size; });
        std::ranges::for_each(from.bases | own, [&](const auto& row) { stage.bases.emplace(into.path, row.second); });
        std::ranges::for_each(from.varied | held_there, [&](Varied held) {
            held.control.offset += static_cast<std::uint32_t>(into.offset - source.offset);
            stage.varied.push_back(std::move(held));
        });
    }

    auto entries(const Field& field, const std::string& path, std::size_t offset, const std::string& place, id value) -> std::expected<void, Refusal> {
        const auto spots = field.members
                           | std::views::transform([&](const material_member* member) { return Spot{.path = joined(path, member->path), .offset = offset + member->offset, .size = size_of(*member)}; })
                           | std::ranges::to<std::vector>();
        const auto& part = *library.get().record(field.members.front()->part);
        const Spot all{.path = joined(path, field.key), .offset = spots.front().offset, .size = spots.back().offset + spots.back().size - spots.front().offset};
        auto* const list = as<NSArray>(value);
        NSDictionary<NSString*, id>* const changes = as<NSDictionary>(value);
        const auto called = [](const std::map<std::string, std::string>& names, const Spot& spot) static {
            const auto found = names.find(spot.path);
            return found != names.end() ? found->second : std::string{};
        };
        const auto change = [&](const std::pair<std::string, id>& row) {
            const auto at = joined(place, row.first);
            const auto found = std::ranges::find_if(spots, [&](const Spot& spot) { return called(stage.names, spot) == row.first || spot.path.substr(all.path.size()) == row.first; });
            return found != spots.end() ? state(part, *found, at, row.second) : refused(at, "is no entry");
        };
        const auto rebuilt = [&] {
            const Stage before = stage;
            clear(all);
            return every(std::views::indices(std::size_t{list.count}), [&](std::size_t index) -> std::expected<void, Refusal> {
                NSDictionary<NSString*, id>* const entry = as<NSDictionary>(list[index]);
                auto* const stated = as<NSString>(entry[@"name"]);
                const auto name = text_of(stated);
                const auto at = stated != nil ? joined(place, name) : std::format("{}[{}]", place, index);
                const auto same = std::views::filter([&](const Spot& spot) { return !name.empty() && called(before.names, spot) == name; });
                const bool twice = !name.empty() && std::ranges::any_of(spots, [&](const Spot& spot) { return called(stage.names, spot) == name; });
                const auto build = [&] {
                    std::ranges::for_each(spots | same | std::views::take(1), [&](const Spot& spot) { carry(before, spot, spots[index]); });
                    stage.names.merge(name.empty() ? std::map<std::string, std::string>{} : std::map<std::string, std::string>{{spots[index].path, name}});
                    return state(part, spots[index], at, without(entry, entry_keys));
                };
                return as<NSString>(list[index]) != nil ? state(part, spots[index], at, list[index])
                       : entry == nil                   ? refused(at, std::format("is {}, no entry", shown(list[index])))
                       : twice                          ? refused(at, "stands there twice")
                                                        : build();
            });
        };
        return value == NSNull.null        ? restore(all, place)
               : changes != nil            ? every(pairs(changes), change)
               : list == nil               ? refused(place, "is no list of entries")
               : list.count > spots.size() ? refused(place, std::format("has {} entries, {} fit", list.count, spots.size()))
                                           : rebuilt();
    }

    auto give(const Field& field, const std::string& path, std::size_t offset, const std::string& place, id value) -> std::expected<void, Refusal> {
        const auto spot = [&](const material_parameter& control) {
            return Spot{.path = joined(path, control.path), .offset = offset + control.offset, .size = control.lanes * graphics::materials::scalar_size(control.scalar)};
        };
        const auto single = [&] {
            const auto& member = *field.members.front();
            return state(*library.get().record(member.part), {.path = joined(path, member.path), .offset = offset + member.offset, .size = size_of(member)}, place, value);
        };
        const auto row = [&]() -> std::expected<void, Refusal> {
            auto* const list = as<NSArray>(value);
            const auto first = spot(*field.controls.front());
            const auto last = spot(*field.controls.back());
            return value == NSNull.null                  ? restore({.path = joined(path, field.key), .offset = first.offset, .size = last.offset + last.size - first.offset}, place)
                   : list.count != field.controls.size() ? refused(place, std::format("needs a list of {}, not {}", field.controls.size(), shown(value)))
                                                         : every(std::views::indices(field.controls.size()), [&](std::size_t index) {
                                                               return set(*field.controls[index], spot(*field.controls[index]), std::format("{}[{}]", place, index), list[index]);
                                                           });
        };
        return !field.members.empty() ? field.many ? entries(field, path, offset, place, value) : single()
               : field.many           ? row()
                                      : set(*field.controls.front(), spot(*field.controls.front()), place, value);
    }

    auto state(const Listed& part, const Spot& spot, const std::string& place, id value) -> std::expected<void, Refusal> {
        NSDictionary<NSString*, id>* const stated = as<NSString>(value) != nil ? @{@"base" : value} : as<NSDictionary>(value);
        const auto fields = fields_of(part);
        const auto change = [&](const std::pair<std::string, id>& row) {
            const auto found = std::ranges::find(fields, row.first, &Field::key);
            const auto at = joined(place, row.first);
            return found != fields.end() ? give(*found, spot.path, spot.offset, at, row.second) : refused(at, std::format("is no field of {}", part.name));
        };
        const auto changes = [&] { return every(pairs(without(stated, base_keys)), change); };
        return value == NSNull.null     ? restore(spot, place)
               : stated == nil          ? refused(place, std::format("is {}, neither a preset nor an object", shown(value)))
               : stated[@"base"] != nil ? stand(part, spot, place, stated[@"base"]).and_then(changes)
                                        : changes();
    }

    auto settle() -> std::expected<void, Refusal> {
        return every(wanted, [&](const Wanted& held) {
            const auto cuts = std::views::indices(held.path.size())
                              | std::views::filter([&](std::size_t at) { return held.path[at] == '.'; })
                              | std::views::reverse
                              | std::views::transform([&](std::size_t at) { return held.path.substr(0U, at); })
                              | std::ranges::to<std::vector>();
            const auto around = [&](const std::string& part) {
                return std::ranges::find_if(stage.names,
                    [&](const auto& row) { return row.second == held.name && inside(row.first, part) && !std::string_view{row.first}.substr(part.empty() ? 0U : part.size() + 1U).contains('.'); });
            };
            const auto near = std::ranges::find_if(cuts, [&](const std::string& part) { return around(part) != stage.names.end(); });
            const auto found = around(near != cuts.end() ? *near : std::string{});
            const auto name = [&]() -> std::expected<void, Refusal> {
                const auto at = std::string_view{found->first}.substr(found->first.rfind('[') + 1U);
                const auto index = std::ranges::fold_left(
                    at | std::views::take_while([](char digit) static { return digit != ']'; }), 0U, [](unsigned sum, char digit) static { return sum * 10U + static_cast<unsigned>(digit - '0'); });
                graphics::materials::store(std::span{stage.record}.subspan(held.offset), held.scalar, static_cast<double>(index));
                return {};
            };
            return found != stage.names.end() ? name() : refused(held.place, std::format("names {}, no entry around it", held.name));
        });
    }

    auto read(const std::string& place, id value) -> std::expected<void, Refusal> {
        return state(whole, {.path = {}, .offset = 0U, .size = whole.get().size}, place, value).and_then([&] { return settle(); });
    }
};

auto checked(const material_library& library, const Stage& stage, const std::string& place) -> std::expected<void, Refusal> {
    const auto& listed = *library.listing(stage.stage);
    const auto varying = stage.varied | std::views::transform(&Varied::control) | std::ranges::to<std::vector>();
    const auto* const broken = graphics::materials::broken(listed, stage.record, varying);
    const auto outside = [&] {
        const auto driver = std::ranges::find_if(varying,
            [&](const material_varying& control) { return control.offset >= broken->offset && control.offset < broken->offset + broken->lanes * graphics::materials::scalar_size(broken->scalar); });
        const bool held = driver != varying.end();
        const auto fixed = std::views::indices(std::size_t{broken->lanes})
                           | std::views::transform([&](std::size_t lane) { return written(static_cast<float>(graphics::materials::loaded(stage.record, *broken, lane))); })
                           | std::views::join_with(std::string_view{", "})
                           | std::ranges::to<std::string>();
        const auto values = held ? std::format("{} to {}", written(driver->least.x), written(driver->most.x)) : fixed;
        return refused(joined(place, place_of(stage, broken->path)), std::format("{} {}, outside {} to {}", held ? "varies over" : "is", values, broken->least, broken->most));
    };
    return broken != nullptr ? std::expected<void, Refusal>{outside()} : std::expected<void, Refusal>{};
}

struct Chain {
    std::reference_wrapper<const material_library> library;
    std::vector<Stage> stages{};

    auto named(const std::string& name) const -> std::uint32_t {
        const auto found = std::ranges::find_if(stages, [&](const Stage& stage) { return !name.empty() && stage.name == name; });
        return found != stages.end() ? static_cast<std::uint32_t>(std::ranges::distance(stages.begin(), found) + 1) : 0U;
    }

    auto listed(const std::string& name) const -> const Listed* _Nullable {
        const auto* const whole = library.get().listing(name);
        return whole != nullptr ? whole : library.get().listing("material_" + name);
    }

    auto surface(id _Nullable value, std::uint32_t absent, const std::string& place) -> std::expected<std::uint32_t, Refusal> {
        auto* const list = as<NSArray>(value);
        const auto held = named(text_of(as<NSString>(value)));
        return value == nil  ? std::expected<std::uint32_t, Refusal>{absent}
               : list != nil ? chained(list, 0U, place)
               : held != 0U  ? std::expected<std::uint32_t, Refusal>{held}
                             : refused(place, std::format("is {}, no surface an earlier stage made", shown(value)));
    }

    auto stage(id value, std::uint32_t before, const std::string& place) -> std::expected<std::uint32_t, Refusal> {
        NSDictionary<NSString*, id>* const node = as<NSDictionary>(value);
        const auto* const known = listed(text_of(as<NSString>(node[@"stage"])));
        const auto name = text_of(as<NSString>(node[@"name"]));
        const auto made = [&](std::uint32_t start, std::uint32_t second) {
            Stage held{.stage = known->name, .record = std::vector<std::byte>(known->size), .name = name, .before = start, .second = second};
            Reader reader{.library = library, .stage = std::move(held), .whole = *known};
            return (known->surfaces == 2U) != (second != 0U) ? refused(place, known->surfaces == 2U ? "joins two surfaces and states no with" : "takes one surface and states a with")
                                                             : reader.read(place, without(node, stage_keys)).and_then([&] { return checked(library, reader.stage, place); }).transform([&] {
                                                                   stages.push_back(std::move(reader.stage));
                                                                   return static_cast<std::uint32_t>(stages.size());
                                                               });
        };
        return node == nil        ? refused(place, "is no stage")
               : known == nullptr ? refused(joined(place, "stage"), std::format("is {}, in no opened listing", node[@"stage"] != nil ? shown(node[@"stage"]) : "missing"), Cause::missing)
               : named(name) != 0U
                   ? refused(joined(place, "name"), std::format("is {}, which an earlier stage has", quoted(name)))
                   : surface(node[@"on"], before, joined(place, "on")).and_then([&](std::uint32_t start) {
                         return surface(node[@"with"], 0U, joined(place, "with")).and_then([&](std::uint32_t second) -> std::expected<std::uint32_t, Refusal> { return made(start, second); });
                     });
    }

    auto chained(NSArray* list, std::uint32_t start, const std::string& place) -> std::expected<std::uint32_t, Refusal> {
        std::uint32_t last = start;
        return every(std::views::indices(std::size_t{list.count}), [&](std::size_t index) {
            return stage(list[index], last, std::format("{}[{}]", place, index)).transform([&](std::uint32_t made) { last = made; });
        }).transform([&] { return last; });
    }
};

// --- [WRITING] -------------------------------------------------------------------------

auto block(char open, const std::vector<std::string>& items, char close, std::size_t indent) -> std::string {
    const auto whole = std::format("{}{}{}", open, items | std::views::join_with(std::string_view{", "}) | std::ranges::to<std::string>(), close);
    const auto margin = std::string(indent + step, ' ');
    const auto rows = [&] {
        return std::format("{}\n{}{}\n{}{}", open, margin, items | std::views::join_with(std::format(",\n{}", margin)) | std::ranges::to<std::string>(), std::string(indent, ' '), close);
    };
    return whole.contains('\n') || indent + whole.size() > widest_line ? rows() : whole;
}

auto stated(const std::string& key, const std::string& value) -> std::string { return std::format("{}: {}", quoted(key), value); }

auto given(bool held, const std::string& key, std::invocable auto value) -> std::vector<std::string> { return held ? std::vector{stated(key, value())} : std::vector<std::string>{}; }

struct Writer {
    std::reference_wrapper<const material_library> library;
    std::reference_wrapper<const Stage> stage;

    auto field(const Varied& varied, std::size_t indent) const -> std::string {
        const auto& held = varied.control.field;
        const auto& kinds = library.get().cases.at("material_field_kind");
        const auto kind = std::ranges::find(kinds, static_cast<std::uint32_t>(held.kind), &std::pair<const std::string, std::uint32_t>::second);
        const auto property = std::ranges::find(library.get().channels, held.property, &material_channel::property);
        const auto* const lane = std::ranges::find(shared_lanes, held.lane, &std::pair<const char*, std::uint32_t>::second);
        std::vector<std::string> rows{stated("kind", quoted(kind != kinds.end() ? kind->first : std::string{}))};
        const auto add = [&](bool stands, const char* key, const auto& value) { rows.append_range(given(stands, key, value)); };
        const auto real = [&](const char* key, float value) { add(std::is_neq(value <=> 0.0F), key, [&] { return written(value); }); };
        const auto whole = [&](const char* key, std::uint32_t value) { add(value != 0U, key, [&] { return std::to_string(value); }); };
        add(held.kind == material_field_kind_image, "image", [&] { return quoted(varied.path); });
        add(held.kind == material_field_kind_property && property != library.get().channels.end(), "property", [&] { return quoted(property->name); });
        add(held.lane != 0U, "lane", [&] { return lane != shared_lanes.end() ? quoted(lane->first) : std::to_string(held.lane); });
        real("radius", held.radius);
        real("scale", held.scale);
        add(held.offset.x != 0.0F || held.offset.y != 0.0F || held.offset.z != 0.0F, "offset", [&] {
            return std::format("[{}, {}, {}]", written(held.offset.x), written(held.offset.y), written(held.offset.z));
        });
        whole("octaves", held.octaves);
        whole("seed", held.seed);
        real("least", held.least);
        real("most", held.most);
        add(held.curve.count > 1U, "curve", [&] {
            return block('[',
                std::span{held.curve.knots}.first(held.curve.count) | std::views::transform([](const material_knot& knot) static {
                    return std::format("[{}, {}]", written(knot.share), written(knot.taken));
                }) | std::ranges::to<std::vector>(),
                ']',
                indent + step);
        });
        return block('{', rows, '}', indent);
    }

    auto varied(const Varied& held, std::size_t first, std::size_t lanes, std::size_t indent) const -> std::string {
        const auto ends = [&](const packed_float4& end) {
            const auto values = std::views::indices(lanes) | std::views::transform([&](std::size_t lane) { return written(end[first + lane]); }) | std::ranges::to<std::vector>();
            return lanes == 1U ? values.front() : block('[', values, ']', indent);
        };
        Varied single = held;
        single.control.field.lane = held.control.field.lane == material_field_lane_each && lanes == 1U ? static_cast<std::uint32_t>(first) : held.control.field.lane;
        return block('{', {stated("least", ends(held.control.least)), stated("most", ends(held.control.most)), stated("field", field(single, indent + step))}, '}', indent);
    }

    auto value(const Listed& listed, const material_parameter& control, std::size_t offset, std::size_t indent) const -> std::string {
        const auto at = offset + control.offset;
        const auto size = graphics::materials::scalar_size(control.scalar);
        const auto prefix = listed.enumerations[static_cast<std::size_t>(std::ranges::distance(listed.parameters.data(), &control))].size() + 1U;
        const auto cases = graphics::materials::viewed(control.cases, control.case_count);
        const auto over = [&](std::size_t lane) {
            return std::ranges::find_if(
                stage.get().varied, [&](const Varied& held) { return held.control.offset <= at + lane * size && at + lane * size < held.control.offset + held.control.lanes * sizeof(float); });
        };
        const auto fixed = [&](std::size_t lane) {
            const auto found = graphics::materials::loaded(std::span{stage.get().record}.subspan(offset), control, lane);
            const auto choice = std::ranges::find_if(cases, [&](const material_case& held) { return std::is_eq(static_cast<double>(held.value) <=> found); });
            return choice != cases.end()                       ? quoted(std::string{choice->name}.substr(prefix))
                   : control.scalar == material_scalar_float32 ? written(static_cast<float>(found))
                                                               : std::format("{:.0f}", found);
        };
        const auto lane = [&](std::size_t index) {
            const auto held = over(index);
            return held != stage.get().varied.end() ? varied(*held, (at + index * size - held->control.offset) / sizeof(float), 1U, indent + step) : fixed(index);
        };
        const auto first = over(0U);
        const bool whole = first != stage.get().varied.end() && first->control.offset == at && first->control.lanes == control.lanes;
        return whole                 ? varied(*first, 0U, control.lanes, indent)
               : control.lanes == 1U ? lane(0U)
                                     : block('[', std::views::indices(std::size_t{control.lanes}) | std::views::transform(lane) | std::ranges::to<std::vector>(), ']', indent);
    }

    auto rows(const Listed& listed, std::size_t offset, const std::string& path, std::size_t indent) const -> std::vector<std::string> {
        const auto base = stage.get().bases.find(path);
        const auto part = [&](const material_member& member, std::size_t depth) {
            const auto at = joined(path, member.path);
            const auto name = stage.get().names.find(at);
            auto made = name != stage.get().names.end() ? std::vector{stated("name", quoted(name->second))} : std::vector<std::string>{};
            made.append_range(rows(*library.get().record(member.part), offset + member.offset, at, depth));
            return block('{', made, '}', depth);
        };
        const auto used = [&](const material_member* member) {
            const auto at = joined(path, member->path);
            const auto bytes = std::span{stage.get().record}.subspan(offset + member->offset, library.get().record(member->part)->size);
            return stage.get().names.contains(at) || stage.get().bases.contains(at) || std::ranges::any_of(bytes, [](std::byte held) static { return held != std::byte{}; });
        };
        const auto list = [&](const Field& field) {
            const auto last = std::ranges::find_last_if(field.members, used);
            const auto count = last.empty() ? 0L : std::ranges::distance(field.members.begin(), last.begin()) + 1L;
            return block('[',
                field.members | std::views::take(count) | std::views::transform([&](const material_member* member) { return part(*member, indent + step); }) | std::ranges::to<std::vector>(),
                ']',
                indent);
        };
        const auto row = [&](const Field& field) {
            return block('[',
                field.controls | std::views::transform([&](const material_parameter* control) { return value(listed, *control, offset, indent + step); }) | std::ranges::to<std::vector>(),
                ']',
                indent);
        };
        auto made = base != stage.get().bases.end() ? std::vector{stated("base", quoted(base->second))} : std::vector<std::string>{};
        made.append_range(fields_of(listed) | std::views::transform([&](const Field& field) {
            return stated(field.key,
                !field.members.empty() ? field.many ? list(field) : part(*field.members.front(), indent)
                : field.many           ? row(field)
                                       : value(listed, *field.controls.front(), offset, indent));
        }));
        return made;
    }
};

// --- [ARRANGEMENT] ---------------------------------------------------------------------

struct Arrangement {
    std::reference_wrapper<const material_library> library;
    std::vector<Stage> stages;
    std::vector<bool> placed{std::vector<bool>(stages.size())};

    auto called(std::uint32_t surface) -> std::string {
        auto& name = stages[surface - 1U].name;
        const auto free = [&](std::uint32_t count) { return std::ranges::none_of(stages, [&](const Stage& stage) { return stage.name == std::format("surface_{}", count); }); };
        name = name.empty() ? std::format("surface_{}", *std::ranges::find_if(std::views::iota(1U), free)) : name;
        return name;
    }

    auto back(std::uint32_t surface) const -> std::vector<std::uint32_t> {
        std::vector<std::uint32_t> found{};
        const auto rest = std::views::indices(stages.size()) | std::views::reverse;
        std::ignore = std::ranges::fold_left(rest, surface, [&](std::uint32_t held, std::size_t) {
            const bool open = held != 0U && !placed[held - 1U];
            found.append_range(std::views::repeat(held, open ? 1 : 0));
            return open ? stages[held - 1U].before : 0U;
        });
        return found | std::views::reverse | std::ranges::to<std::vector>();
    }

    auto chain(const std::vector<std::uint32_t>& surfaces, std::uint32_t start, const std::string& place) -> std::vector<Placed> {
        std::vector<Placed> made{};
        std::ignore = std::ranges::fold_left(surfaces, start, [&](std::uint32_t before, std::uint32_t surface) {
            auto& stage = stages[surface - 1U];
            stage.place = std::format("{}[{}]", place, made.size());
            Placed held{.node = surface - 1U, .on = stage.before != before ? called(stage.before) : std::string{}};
            const bool known = stage.second != 0U && placed[stage.second - 1U];
            held.shared = known ? called(stage.second) : std::string{};
            held.with = stage.second != 0U && !known ? chain(back(stage.second), 0U, stage.place + ".with") : std::vector<Placed>{};
            placed[surface - 1U] = true;
            made.push_back(std::move(held));
            return surface;
        });
        return made;
    }

    auto text(const std::vector<Placed>& chained, std::size_t indent) const -> std::string {
        return block('[',
            chained | std::views::transform([&](const Placed& held) {
                const auto& stage = stages[held.node];
                const auto& listed = *library.get().listing(stage.stage);
                const auto short_name = stage.stage.starts_with("material_") ? stage.stage.substr(std::string_view{"material_"}.size()) : stage.stage;
                std::vector<std::string> rows{stated("stage", quoted(short_name))};
                rows.append_range(given(!stage.name.empty(), "name", [&] { return quoted(stage.name); }));
                rows.append_range(given(!held.on.empty(), "on", [&] { return quoted(held.on); }));
                rows.append_range(given(!held.shared.empty(), "with", [&] { return quoted(held.shared); }));
                rows.append_range(given(!held.with.empty(), "with", [&] { return text(held.with, indent + step); }));
                rows.append_range(Writer{.library = library, .stage = stage}.rows(listed, 0U, {}, indent + step));
                return block('{', rows, '}', indent + step);
            }) | std::ranges::to<std::vector>(),
            ']',
            indent);
    }
};

auto arranged(const material_library& library, std::vector<Stage> stages, std::size_t formed) -> std::expected<std::unique_ptr<material_design>, Refusal> {
    std::ranges::for_each(stages, [](Stage& stage) static { stage.place.clear(); });
    Arrangement arrangement{.library = library, .stages = std::move(stages)};
    const auto spine = arrangement.back(static_cast<std::uint32_t>(arrangement.stages.size()));
    const auto turn = std::ranges::find(spine, static_cast<std::uint32_t>(formed));
    const auto make = [&] {
        const auto first = arrangement.chain({spine.begin(), turn + 1}, 0U, "formed");
        const auto after = arrangement.chain({turn + 1, spine.end()}, *turn, "weathered");
        std::vector<std::string> rows{stated("formed", arrangement.text(first, step))};
        rows.append_range(given(!after.empty(), "weathered", [&] { return arrangement.text(after, step); }));
        auto text = block('{', rows, '}', 0U) + "\n";
        return std::make_unique<material_design>(library, std::move(arrangement.stages), formed, std::move(text));
    };
    return turn == spine.end() ? refused({}, "measures relief on a stage outside the chain of the finished surface") : std::expected<std::unique_ptr<material_design>, Refusal>{make()};
}

// --- [DESIGNS] -------------------------------------------------------------------------

auto designed(const material_library& library, id value, std::span<const Stage> before = {}) -> std::expected<std::unique_ptr<material_design>, Refusal> {
    NSDictionary<NSString*, id>* const document = as<NSDictionary>(value);
    auto* const formed = as<NSArray>(document[@"formed"]);
    auto* const weathered = as<NSArray>(document[@"weathered"]);
    const auto strays = pairs(without(document != nil ? document : @{}, design_keys));
    Chain chain{.library = library};
    const auto carried = [&] {
        const auto held = before | std::views::transform(&Stage::varied) | std::views::join | std::ranges::to<std::vector>();
        std::ranges::for_each(chain.stages, [&](Stage& stage) {
            std::ranges::for_each(stage.varied, [&](Varied& varied) {
                const auto same = std::ranges::find_if(held, [&](const Varied& known) { return !varied.path.empty() && known.path == varied.path && known.image != nil; });
                varied.image = varied.image == nil && same != held.end() ? same->image : varied.image;
            });
        });
    };
    return document == nil                                     ? refused({}, "is no object")
           : !strays.empty()                                   ? refused(strays.front().first, "is no part of a design")
           : formed.count == 0U                                ? refused("formed", "is no list of stages")
           : document[@"weathered"] != nil && weathered == nil ? refused("weathered", "is no list of stages")
                                                               : chain.chained(formed, 0U, "formed").and_then([&](std::uint32_t last) {
                                                                     return chain.chained(weathered, last, "weathered").and_then([&](std::uint32_t) {
                                                                         carried();
                                                                         return arranged(library, std::move(chain.stages), last);
                                                                     });
                                                                 });
}

auto tokens(std::string_view place) -> std::vector<std::string> {
    return place
           | std::views::chunk_by([](char before, char after) static { return before != '.' && after != '.' && after != '['; })
           | std::views::transform([](const auto& part) static { return part | std::ranges::to<std::string>(); })
           | std::views::filter([](const std::string& part) static { return part != "."; })
           | std::ranges::to<std::vector>();
}

auto index_of(const std::string& token) -> std::size_t {
    return std::ranges::fold_left(token | std::views::filter([](char letter) static { return letter >= '0' && letter <= '9'; }), 0UZ, [](std::size_t sum, char digit) static {
        return sum * 10U + static_cast<std::size_t>(digit - '0');
    });
}

auto rebuilt(const material_design& design, const std::string& place, id value) -> std::expected<std::unique_ptr<material_design>, Refusal> {
    const auto steps = tokens(place);
    return parsed(design.text).and_then([&](id root) {
        const auto down = [](id held, const std::string& token) static -> id {
            auto* const list = as<NSArray>(held);
            const auto index = index_of(token);
            return token.starts_with('[') ? index < list.count ? list[index] : nil : as<NSDictionary>(held)[key_of(token)];
        };
        const id parent = std::ranges::fold_left(steps | std::views::take(std::max(steps.size(), 1UZ) - 1U), root, down);
        NSMutableDictionary<NSString*, id>* const keyed = as<NSMutableDictionary>(parent);
        auto* const listed = as<NSMutableArray>(parent);
        const bool indexed = !steps.empty() && steps.back().starts_with('[');
        const auto replace = [&] {
            value == NSNull.null ? [keyed removeObjectForKey:key_of(steps.back())]
            : indexed            ? [listed replaceObjectAtIndex:index_of(steps.back()) withObject:value]
                                 : [keyed setObject:value forKey:key_of(steps.back())];
            return designed(design.library, root, design.stages);
        };
        const bool reached = !steps.empty() && (indexed ? index_of(steps.back()) < listed.count && value != NSNull.null : keyed != nil);
        return reached ? replace() : refused(place, "is no place of the design");
    });
}

auto edited(const material_design& design, const std::string& place, id value) -> std::expected<std::unique_ptr<material_design>, Refusal> {
    const auto holds = [&](const Stage& stage) { return !stage.place.empty() && (stage.place == place || inside(place, stage.place)); };
    const auto held = std::ranges::max_element(design.stages, {}, [&](const Stage& stage) { return holds(stage) ? stage.place.size() : 0U; });
    const auto steps = holds(*held) ? tokens(std::string_view{place}.substr(held->place.size())) : std::vector<std::string>{};
    const bool whole = as<NSDictionary>(value)[@"stage"] != nil;
    const bool chained = !holds(*held) || (steps.empty() && whole) || (!steps.empty() && std::ranges::contains(stage_keys, steps.front()));
    const auto changed = [&] {
        const id nested = std::ranges::fold_left(steps | std::views::reverse, value, [](id inner, const std::string& key) static -> id { return @{key_of(key) : inner}; });
        Reader reader{.library = design.library, .stage = *held, .whole = *design.library.get().listing(held->stage)};
        const auto carried = [&] {
            auto stages = design.stages;
            std::ranges::for_each(reader.stage.varied, [&](Varied& varied) {
                const auto known = std::ranges::find_if(held->varied, [&](const Varied& old) { return !varied.path.empty() && old.path == varied.path; });
                varied.image = varied.image == nil && known != held->varied.end() ? known->image : varied.image;
            });
            stages[static_cast<std::size_t>(std::ranges::distance(design.stages.begin(), held))] = std::move(reader.stage);
            return arranged(design.library, std::move(stages), design.formed);
        };
        return reader.read(held->place, nested).and_then([&] { return checked(design.library, reader.stage, held->place); }).and_then(carried);
    };
    return chained ? rebuilt(design, place, value) : changed();
}

auto created(const material_library& library, const material_graph& graph, std::span<const material_image> images) -> std::expected<std::unique_ptr<material_design>, Refusal> {
    const auto nodes = graphics::materials::viewed(graph.nodes, graph.count);
    std::vector<Stage> stages{};
    const auto stage = [&](std::size_t index) -> std::expected<void, Refusal> {
        const auto node = graphics::materials::kept(nodes[index]);
        const auto place = std::format("nodes[{}]", index);
        const auto* const listed = library.listing(node.stage);
        const auto* const preset = listed != nullptr && !node.base.empty() ? listed->preset(node.base) : nullptr;
        const auto keep = [&] {
            const auto varied = std::views::indices(node.varying.size()) | std::views::transform([&](std::size_t varying) {
                const auto image = std::ranges::find_if(images, [&](const material_image& held) { return held.node == index && held.varying == varying; });
                auto control = node.varying[varying];
                const auto texture = graphics::materials::borrowed(std::exchange(control.field.image, nullptr));
                return Varied{.control = control, .path = image != images.end() ? image->path : "", .image = texture};
            }) | std::ranges::to<std::vector>();
            stages.push_back({
                .stage = node.stage,
                .record = node.record,
                .name = node.name,
                .before = node.before,
                .second = node.second,
                .names = node.names.empty() && preset != nullptr ? graphics::materials::named(preset->entries, preset->entry_count) : node.names,
                .bases = node.base.empty() ? std::map<std::string, std::string>{} : std::map<std::string, std::string>{{{}, node.base}},
                .varied = varied,
            });
            return checked(library, stages.back(), place);
        };
        return listed == nullptr                                 ? refused(place, std::format("is {}, in no opened listing", node.stage), Cause::missing)
               : listed->size != node.record.size()              ? refused(place, std::format("holds {} bytes, {} has {}", node.record.size(), node.stage, listed->size))
               : node.before > index || node.second > index      ? refused(place, "reads a surface formed after it")
               : (listed->surfaces == 2U) != (node.second != 0U) ? refused(place, listed->surfaces == 2U ? "takes a second surface" : "takes one surface")
               : !node.base.empty() && preset == nullptr         ? refused(place, std::format("stands on {}, no preset of {}", node.base, node.stage))
                                                                 : keep();
    };
    return nodes.empty() || graph.formed > nodes.size()
               ? refused({}, "holds no stage, or measures relief on one it does not hold")
               : every(std::views::indices(nodes.size()), stage).and_then([&] { return arranged(library, std::move(stages), graph.formed > 0U ? graph.formed : nodes.size()); });
}

auto noded(const std::vector<Stage>& stages) -> std::vector<graphics::materials::Node> {
    return stages | std::views::transform([](const Stage& stage) static {
        const auto base = stage.bases.find({});
        return graphics::materials::Node{
            .stage = stage.stage,
            .record = stage.record,
            .varying = stage.varied | std::views::transform([](const Varied& held) static {
                auto control = held.control;
                control.field.image = (__bridge void*)held.image;
                return control;
            }) | std::ranges::to<std::vector>(),
            .before = stage.before,
            .second = stage.second,
            .base = base != stage.bases.end() ? base->second : std::string{},
            .name = stage.name,
            .names = stage.names,
        };
    }) | std::ranges::to<std::vector>();
}

auto kept(material_design* _Nullable* _Nonnull into) {
    return [into](std::unique_ptr<material_design> made) { *into = made.release(); };
}

}

material_design::material_design(const material_library& held, std::vector<Stage> made, std::size_t relieved, std::string written)
    : library{held}, stages{std::move(made)}, formed{relieved}, text{std::move(written)}, surfaces{noded(stages), formed} {
    std::ranges::for_each(std::views::indices(stages.size()), [&](std::size_t node) {
        const auto& varied = stages[node].varied;
        const auto pictured = std::views::filter([&](std::size_t varying) { return varied[varying].control.field.kind == material_field_kind_image; });
        std::ranges::for_each(std::views::indices(varied.size()) | pictured, [&](std::size_t varying) { images.push_back({.path = varied[varying].path.c_str(), .node = node, .varying = varying}); });
    });
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto material_design_read(const material_library* library, const char* text, size_t size, material_design* _Nullable* _Nonnull design, const material_error* _Nullable* _Nullable error) noexcept
    -> material_status {
    return answered(error, contain([&]() -> std::expected<void, Refusal> {
        const auto held = graphics::materials::viewed(text, size);
        return parsed({held.data(), held.size()}).and_then([&](id value) { return designed(*library, value); }).transform(kept(design));
    }));
}

auto material_design_create(const material_library* library,
    const material_graph* graph,
    const material_image* _Nullable images,
    size_t count,
    material_design* _Nullable* _Nonnull design,
    const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return answered(error, contain([&]() -> std::expected<void, Refusal> { return created(*library, *graph, graphics::materials::viewed(images, count)).transform(kept(design)); }));
}

auto material_design_edit(
    const material_design* design, const char* place, const char* _Nullable value, material_design* _Nullable* _Nonnull changed, const material_error* _Nullable* _Nullable error) noexcept
    -> material_status {
    return answered(error, contain([&]() -> std::expected<void, Refusal> {
        const auto* const stated = value;
        return parsed(stated != nullptr ? stated : "null").and_then([&](id held) { return edited(*design, place, held); }).transform(kept(changed));
    }));
}

auto material_design_graph_read(const material_design* design) noexcept -> const material_graph* { return &design->surfaces.graph; }

auto material_design_text_read(const material_design* design) noexcept -> const char* { return design->text.c_str(); }

auto material_design_place_read(const material_design* design, size_t node) noexcept -> const char* { return node < design->stages.size() ? design->stages[node].place.c_str() : ""; }

auto material_design_images_read(const material_design* design, const material_image* _Nullable* _Nonnull images) noexcept -> size_t {
    *images = design->images.data();
    return design->images.size();
}

auto material_design_image_set(material_design* design, size_t image, void* _Nullable texture) noexcept -> void {
    const auto set = [&](const material_image& held) {
        design->stages[held.node].varied[held.varying].image = graphics::materials::borrowed(texture);
        design->surfaces.nodes[held.node].varying[held.varying].field.image = texture;
    };
    std::ranges::for_each(design->images | std::views::drop(static_cast<std::ptrdiff_t>(std::min(image, design->images.size()))) | std::views::take(1), set);
}

auto material_design_destroy(material_design* _Nullable design) noexcept -> void { std::default_delete<material_design>{}(design); }
