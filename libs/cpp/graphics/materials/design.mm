#include <algorithm>
#include <charconv>
#include <cmath>
#include <limits>

#include "graphics/materials/library.hpp"

using graphics::materials::Library;
using graphics::materials::Record_definition;
using graphics::scheduling::Cause;
using graphics::scheduling::contain;
using graphics::scheduling::each;
using graphics::scheduling::Failure;
using graphics::scheduling::target_of;
using graphics::scheduling::viewed;

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto widest_line = 160UZ;
constexpr auto step = 4UZ;
constexpr auto most_lanes = sizeof(packed_float4) / sizeof(float);
constexpr std::array shared_lanes{std::pair{"each", std::uint32_t{material_field_lane_each}}, std::pair{"luminance", std::uint32_t{material_field_lane_luminance}}};
constexpr std::array field_spaces{
    std::pair{"automatic", material_field_space_automatic},
    std::pair{"site", material_field_space_site},
    std::pair{"stock", material_field_space_stock},
    std::pair{"raster", material_field_space_raster}
};
constexpr std::array<std::string_view, 4U> stage_keys{"stage", "name", "on", "with"};
constexpr std::array<std::string_view, 4U> design_keys{"formed", "weathered", "fields", "source"};
constexpr std::array<std::string_view, 4U> varied_keys{"least", "most", "field", "lane"};
constexpr std::array<std::string_view, 2U> base_keys{"base", "source"};
constexpr std::array<std::string_view, 1U> entry_keys{"name"};

}

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Field_binding {
    material_varying control;
    std::string path{};
    std::string reference{};
    std::optional<std::uint32_t> lane{};
};

struct Design_stage {
    std::string stage;
    std::vector<std::byte> record;
    std::string name{};
    std::uint32_t before{};
    std::uint32_t second{};
    std::map<std::string, std::string> names{};
    std::map<std::string, std::string> bases{};
    std::map<std::string, std::string> sources{};
    std::vector<Field_binding> varied{};
    std::string place{};
    bool on{};
};

}

struct material_design {
    material_design(const Library& held, std::vector<Design_stage> made, std::size_t relieved, std::string written, std::map<std::string, Field_binding> named, std::string origin);

    material_design(material_design&&) = delete;

    std::shared_ptr<const Library> library;
    std::vector<Design_stage> stages;
    std::size_t formed;
    std::string text;
    std::map<std::string, Field_binding> fields;
    std::string source;
    graphics::materials::Graph surfaces;
    std::vector<material_image> images{};
};

namespace {

struct Refusal : Failure {
    explicit(false) Refusal(Failure held, std::string where = {})
        : Failure{std::move(held)}, place{std::move(where)} {}

    std::string place;
};

struct Record_field {
    std::string key;
    std::vector<const material_parameter*> controls{};
    std::vector<const material_member*> members{};
    std::uint32_t offset;
    bool many;
};

struct Record_slice {
    std::string path;
    std::size_t offset;
    std::size_t size;
};

struct Entry_reference {
    std::string path;
    std::string place;
    std::string name;
    std::size_t offset;
    material_scalar scalar;
};

struct Json_member {
    std::string key;
    id value;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DIAGNOSTICS]

auto refused(const std::string& place, const std::string& reason, Cause cause = Cause::invalid) -> std::unexpected<Refusal> {
    return std::unexpected{Refusal{{.cause = cause, .message = std::format("{} {}", place.empty() ? "the design" : place, reason)}, place}};
}

auto answered(std::optional<const material_error* _Nullable&> error, std::expected<void, Refusal> outcome) noexcept -> material_status {
    const auto status = graphics::materials::answered(std::nullopt, outcome ? std::expected<void, Failure>{} : graphics::scheduling::failure(outcome.error().cause, {}));
    std::ranges::for_each(error, [&](const material_error* _Nullable& into) {
        into = outcome ? nullptr : new(std::nothrow) material_error{.status = status, .message = std::exchange(outcome.error().message, {}), .place = std::exchange(outcome.error().place, {})};
    });
    return status;
}

// --- [JSON]

template <typename Held, typename Kind = std::remove_pointer_t<Held>>
auto as(NSObject* _Nullable value) -> Held {
    return [value isKindOfClass:[Kind class]] ? static_cast<Held>(value) : nil;
}

auto key_of(std::string_view text) -> NSString* { return [[NSString alloc] initWithBytes:text.data() length:text.size() encoding:NSUTF8StringEncoding]; }

auto text_of(NSString* _Nullable held) -> std::string { return std::string{graphics::scheduling::text(held)}; }

auto shown(id value) -> std::string {
    NSData* const made = [NSJSONSerialization dataWithJSONObject:value options:NSJSONWritingFragmentsAllowed | NSJSONWritingWithoutEscapingSlashes error:nil];
    return made != nil ? text_of([[NSString alloc] initWithData:made encoding:NSUTF8StringEncoding]) : std::string{};
}

auto json_string(const std::string& text) -> std::string { return shown(key_of(text)); }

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

auto pairs(NSDictionary<NSString*, id>* held) -> std::vector<Json_member> {
    NSArray<NSString*>* const keys = [held.allKeys sortedArrayUsingSelector:@selector(compare:)];
    return std::views::indices(keys.count)
           | std::views::transform([=](NSUInteger index) { return Json_member{.key = text_of(keys[index]), .value = held[keys[index]]}; })
           | std::ranges::to<std::vector>();
}

auto written(float value) -> std::string { return std::format("{}", value + 0.0F); }

// --- [PATHS]

auto joined(const std::string& path, const std::string& key) -> std::string { return path.empty() ? key : key.starts_with('[') ? path + key : std::format("{}.{}", path, key); }

auto inside(std::string_view path, std::string_view part) -> bool {
    return part.empty() ? !path.empty() : path.size() > part.size() && path.starts_with(part) && (path[part.size()] == '.' || path[part.size()] == '[');
}

auto index_of(const std::string& token) -> std::size_t {
    constexpr auto absent = std::numeric_limits<std::size_t>::max();
    const auto read = [&] {
        auto index = std::size_t{};
        const auto* const end = &token.back();
        const auto held = std::from_chars(&token[1U], end, index);
        return held.ec == std::errc{} && held.ptr == end ? index : absent;
    };
    return token.size() > 2U && token.front() == '[' && token.back() == ']' ? read() : absent;
}

auto rebased(const std::map<std::string, std::string>& held, const std::string& from, const std::string& into, bool root = false) -> std::map<std::string, std::string> {
    return held | std::views::filter([&](const auto& row) { return (root && row.first == from) || inside(row.first, from); }) | std::views::transform([&](const auto& row) {
        const auto tail = std::string_view{row.first}.substr(from.size());
        return std::pair{tail.empty() ? into : joined(into, std::string{tail.substr(tail.starts_with('.') ? 1U : 0U)}), row.second};
    }) | std::ranges::to<std::map<std::string, std::string>>();
}

auto fields_of(const Record_definition& listed) -> std::vector<Record_field> {
    std::vector<Record_field> made{};
    const auto keep = [&](std::string_view path, std::uint32_t offset, auto add) {
        const std::string key{path.substr(0U, path.find('['))};
        const auto found = std::ranges::find(made, key, &Record_field::key);
        add(found != made.end() ? *found : made.emplace_back(Record_field{.key = key, .offset = offset, .many = path.ends_with(']')}));
    };
    const auto own = std::views::filter([](const auto& held) static { return !std::string_view{held.path}.contains('.'); });
    std::ranges::for_each(listed.parameters | own, [&](const material_parameter& control) { keep(control.path, control.offset, [&](Record_field& field) { field.controls.push_back(&control); }); });
    std::ranges::for_each(listed.members | own, [&](const material_member& member) { keep(member.path, member.offset, [&](Record_field& field) { field.members.push_back(&member); }); });
    std::ranges::stable_sort(made, {}, &Record_field::offset);
    return made;
}

auto place_of(const Design_stage& stage, std::string_view path) -> std::string {
    const auto parts = path | std::views::split('.') | std::ranges::to<std::vector<std::string>>();
    return std::ranges::fold_left(parts, std::pair<std::string, std::string>{}, [&](const auto& held, const std::string& part) {
        const auto real = joined(held.first, part);
        const auto named = stage.names.find(real);
        const auto list = named != stage.names.end() ? joined(held.second, part.substr(0U, part.find('['))) : std::string{};
        return std::pair{real, named != stage.names.end() ? joined(list, named->second) : joined(held.second, part)};
    }).second;
}

// --- [DECODING]

struct Record_decoder {
    std::reference_wrapper<const Library> library;
    Design_stage stage;
    std::reference_wrapper<const Record_definition> whole;
    std::reference_wrapper<const std::map<std::string, Field_binding>> fields;
    std::vector<Entry_reference> wanted{};

    // --- [RECORD_SLICES]

    auto clear(const Record_slice& spot) -> void {
        std::ranges::fill(std::span{stage.record}.subspan(spot.offset, spot.size), std::byte{});
        release(spot);
        std::erase_if(stage.names, [&](const auto& row) { return inside(row.first, spot.path); });
        std::erase_if(stage.bases, [&](const auto& row) { return row.first == spot.path || inside(row.first, spot.path); });
        std::erase_if(stage.sources, [&](const auto& row) { return row.first == spot.path || inside(row.first, spot.path); });
    }

    auto release(const Record_slice& spot) -> void {
        const auto touches = [&](std::size_t at, std::size_t size) { return at < spot.offset + spot.size && spot.offset < at + size; };
        const auto remained = [&](const Field_binding& held) {
            const auto& control = held.control;
            const auto size = material_scalar_size(control.scalar);
            const auto selected = [&](std::size_t lane) { return !touches(control.offset + lane * size, size); };
            const auto single = [&](std::size_t lane) {
                auto made = held;
                made.control.offset += static_cast<std::uint32_t>(lane * size);
                made.control.lanes = 1U;
                made.control.least.x = control.least[lane];
                made.control.most.x = control.most[lane];
                made.lane = control.field.lane == material_field_lane_each ? std::optional{static_cast<std::uint32_t>(lane)} : held.lane;
                made.control.field.lane = made.lane.value_or(control.field.lane);
                return made;
            };
            return std::views::indices(std::size_t{control.lanes}) | std::views::filter(selected) | std::views::transform(single) | std::ranges::to<std::vector>();
        };
        const auto overlaps = [&](const Field_binding& held) { return touches(held.control.offset, std::size_t{held.control.lanes} * material_scalar_size(held.control.scalar)); };
        auto retained = stage.varied | std::views::filter(overlaps) | std::views::transform(remained) | std::views::join | std::ranges::to<std::vector>();
        std::erase_if(stage.varied, overlaps);
        stage.varied.append_range(std::move(retained) | std::views::as_rvalue);
    }

    auto size_of(const material_member& member) const -> std::size_t { return library.get().record(member.part)->size; }

    // --- [BASES]

    auto lay(const Record_definition& part, const material_preset& preset, const std::string& root, std::size_t offset, const Record_slice& spot) -> std::expected<void, Refusal> {
        const auto names = rebased(graphics::materials::named(viewed(preset.entries, preset.entry_count)), {}, root);
        clear(spot);
        std::ranges::copy(viewed(static_cast<const std::byte*>(preset.record), part.size).subspan(spot.offset - offset, spot.size), std::span{stage.record}.subspan(spot.offset).begin());
        stage.names.merge(rebased(names, spot.path, spot.path));
        stage.bases.merge(root == spot.path ? std::map<std::string, std::string>{{root, preset.name}} : std::map<std::string, std::string>{});
        return {};
    }

    auto stand(const Record_definition& part, const Record_slice& spot, const std::string& place, id named) -> std::expected<void, Refusal> {
        const auto found = part.preset(text_of(as<NSString*>(named)));
        return found ? lay(part, *found, spot.path, spot.offset, spot)
                     : refused(place, std::format("stands on {}, no preset of {}, which has {:n:s}", shown(named), part.name, part.presets | std::views::transform(&material_preset::name)));
    }

    auto restore(const Record_slice& spot, const std::string& place) -> std::expected<void, Refusal> {
        const auto around = stage.bases | std::views::filter([&](const auto& row) { return row.first == spot.path || inside(spot.path, row.first); }) | std::ranges::to<std::vector>();
        const auto returned = [&] -> std::expected<void, Refusal> {
            const auto& [nearest, name] = *std::ranges::max_element(around, {}, [](const auto& row) static { return row.first.size(); });
            const auto member = std::ranges::find(whole.get().members, nearest, [](const material_member& held) static { return std::string{held.path}; });
            const auto& part = nearest.empty() ? whole.get() : *library.get().record(member->part);
            return lay(part, *part.preset(name), nearest, nearest.empty() ? 0UZ : std::size_t{member->offset}, spot);
        };
        return around.empty() ? refused(place, "stands on no preset to return to") : returned();
    }

    // --- [NUMBERS]

    static auto number(id _Nullable value, const std::string& place, material_scalar scalar) -> std::expected<double, Refusal> {
        auto* const held = as<NSNumber*>(value);
        const auto stated = held.doubleValue;
        const auto [least, most] = graphics::materials::limits_of(scalar);
        const bool beyond = !(stated >= least && stated <= most);
        const bool real = scalar == material_scalar_float32;
        return held == nil                                                       ? refused(place, std::format("is {}, no number", value != nil ? shown(value) : "missing"))
               : real && beyond                                                  ? refused(place, std::format("is {}, more than a float holds", stated))
               : !real && (beyond || std::is_neq(std::trunc(stated) <=> stated)) ? refused(place, std::format("is {}, no whole number from {:.0f} to {:.0f}", stated, least, most))
                                                                                 : std::expected<double, Refusal>{stated};
    }

    static auto lanes_of(id _Nullable value, const std::string& place, std::size_t lanes, material_scalar scalar = material_scalar_float32) -> std::expected<packed_float4, Refusal> {
        auto* const list = as<NSArray*>(value);
        const std::array single{value};
        NSArray* const row = lanes == 1U && value != nil ? [NSArray arrayWithObjects:single.data() count:1U] : list;
        std::array<float, most_lanes> made{};
        const auto read = [&] {
            return each(std::views::indices(lanes), [&](std::size_t lane) {
                const auto at = lanes == 1U ? place : std::format("{}[{}]", place, lane);
                return number(row[lane], at, scalar).and_then([&](double held) -> std::expected<void, Refusal> {
                    const auto [least, most] = graphics::materials::limits_of(scalar);
                    made[lane] = static_cast<float>(held);
                    const auto rounded = double{made[lane]};
                    return rounded >= least && rounded <= most ? std::expected<void, Refusal>{} : refused(at, "is outside the scalar range");
                });
            });
        };
        return (row.count != lanes ? refused(place, std::format("needs {} numbers, not {}", lanes, value != nil ? shown(value) : "none")) : read()).transform([&] {
            return packed_float4{made[0], made[1], made[2], made[3]};
        });
    }

    // --- [CONTROLS]

    static auto field(const Library& library, NSDictionary<NSString*, id>* stated, const std::string& place, Field_binding& made) -> std::expected<void, Refusal> {
        auto& held = made.control.field;
        const auto real = [&](id value, const std::string& at, float& into) { return number(value, at, material_scalar_float32).transform([&](double found) { into = static_cast<float>(found); }); };
        const auto count = [&](id value, const std::string& at, std::uint32_t& into) {
            return number(value, at, material_scalar_uint32).transform([&](double found) { into = static_cast<std::uint32_t>(found); });
        };
        const auto kind = [&](id value, const std::string& at) -> std::expected<void, Refusal> {
            const auto found = library.kinds.find(text_of(as<NSString*>(value)));
            held.kind = found != library.kinds.end() ? found->second : held.kind;
            return found != library.kinds.end() ? std::expected<void, Refusal>{} : refused(at, std::format("is {}, no kind of field", shown(value)));
        };
        const auto property = [&](id value, const std::string& at) -> std::expected<void, Refusal> {
            const auto found = std::ranges::find(library.channels, text_of(as<NSString*>(value)), [](const material_channel& channel) static { return std::string_view{channel.name}; });
            held.property = found != library.channels.end() ? found->property : held.property;
            return found != library.channels.end() ? std::expected<void, Refusal>{} : refused(at, std::format("is {}, no property of a surface", shown(value)));
        };
        const auto lane = [&](id value, const std::string& at) {
            const auto* const found = std::ranges::find(shared_lanes, text_of(as<NSString*>(value)), [](const auto& row) static { return std::string{row.first}; });
            held.lane = found != shared_lanes.end() ? found->second : held.lane;
            return found != shared_lanes.end() ? std::expected<void, Refusal>{} : count(value, at, held.lane);
        };
        const auto space = [&](id value, const std::string& at) -> std::expected<void, Refusal> {
            const auto* const found = std::ranges::find(field_spaces, text_of(as<NSString*>(value)), &std::pair<const char*, material_field_space>::first);
            held.space = found != field_spaces.end() ? found->second : held.space;
            return found != field_spaces.end() ? std::expected<void, Refusal>{} : refused(at, std::format("is {}, no coordinate space", shown(value)));
        };
        const auto image = [&](id value, const std::string& at) -> std::expected<void, Refusal> {
            auto* const path = as<NSString*>(value);
            made.path = text_of(path);
            return path != nil ? std::expected<void, Refusal>{} : refused(at, std::format("is {}, no path", shown(value)));
        };
        const auto curve = [&](id value, const std::string& at) -> std::expected<void, Refusal> {
            auto* const list = as<NSArray*>(value);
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
                                                                : each(std::views::indices(std::size_t{list.count}), knot);
        };
        return stated[@"kind"] == nil ? refused(joined(place, "kind"), "names no kind of field") : each(pairs(stated), [&](const Json_member& row) {
            const auto& [key, value] = row;
            const auto at = joined(place, key);
            return key == "kind"       ? kind(value, at)
                   : key == "image"    ? image(value, at)
                   : key == "property" ? property(value, at)
                   : key == "lane"     ? lane(value, at)
                   : key == "space"    ? space(value, at)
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

    auto vary(NSDictionary<NSString*, id>* stated, const material_parameter& control, const Record_slice& spot, const std::string& place) -> std::expected<void, Refusal> {
        const auto size = material_scalar_size(control.scalar);
        const auto lanes = spot.size / size;
        auto* const law = as<NSDictionary<NSString*, id>*>(stated[@"field"]);
        auto* const name = as<NSString*>(stated[@"field"]);
        Field_binding made{.control = {.offset = static_cast<std::uint32_t>(spot.offset), .lanes = static_cast<std::uint32_t>(lanes), .scalar = control.scalar}};
        const auto read = [&] -> std::expected<void, Refusal> {
            const auto at = joined(place, "field");
            const auto found = fields.get().find(text_of(name));
            const auto used = [&] -> std::expected<void, Refusal> {
                made.control.field = found->second.control.field;
                made.path = found->second.path;
                made.reference = found->first;
                return stated[@"lane"] == nil ? std::expected<void, Refusal>{} : number(stated[@"lane"], joined(place, "lane"), material_scalar_uint32).transform([&](double lane) {
                    made.lane = static_cast<std::uint32_t>(lane);
                    made.control.field.lane = *made.lane;
                });
            };
            return law != nil && stated[@"lane"] != nil ? refused(place, "states a lane beside an unnamed field")
                   : law != nil                         ? field(library, law, at, made)
                   : found != fields.get().end()        ? used()
                   : name != nil                        ? refused(at, std::format("has no field named {}", json_string(text_of(name))), Cause::missing)
                                                        : refused(at, "takes a field object or its name");
        };
        const auto keep = [&] {
            std::ranges::for_each(std::views::indices(lanes),
                [&](std::size_t lane) { graphics::materials::store(std::span{stage.record}.subspan(spot.offset + lane * size), control.scalar, double{made.control.least[lane]}); });
            stage.varied.push_back(std::move(made));
        };
        return control.case_count > 0U                   ? refused(place, "is a choice, which no field can vary")
               : without(stated, varied_keys).count > 0U ? refused(place, "takes least, most, field and an optional lane")
                                                         : lanes_of(stated[@"least"], joined(place, "least"), lanes, control.scalar)
                                                               .and_then([&](packed_float4 least) {
                                                                   made.control.least = least;
                                                                   return lanes_of(stated[@"most"], joined(place, "most"), lanes, control.scalar);
                                                               })
                                                               .and_then([&](packed_float4 most) {
                                                                   made.control.most = most;
                                                                   return read();
                                                               })
                                                               .transform(keep);
    }

    auto choose(const Record_definition& part, const material_parameter& control, const Record_slice& spot, const std::string& place, NSString* name) -> std::expected<void, Refusal> {
        const auto prefix = part.enumerations[static_cast<std::size_t>(std::ranges::distance(part.parameters.data(), &control))] + "_";
        const auto cases = viewed(control.cases, control.case_count);
        const auto found = std::ranges::find(cases, prefix + text_of(name), [](const material_case& held) static { return std::string{held.name}; });
        const auto entry = [&] -> std::expected<void, Refusal> {
            wanted.push_back({.path = spot.path, .place = place, .name = text_of(name), .offset = spot.offset, .scalar = control.scalar});
            return {};
        };
        const auto chosen = [&] -> std::expected<void, Refusal> {
            graphics::materials::store(std::span{stage.record}.subspan(spot.offset), control.scalar, static_cast<double>(found->value));
            return {};
        };
        return control.case_count == 0U && control.scalar != material_scalar_float32 ? entry()
               : found != cases.end() ? chosen()
                                      : refused(place,
                                            control.case_count > 0U ? std::format("is {}, none of {:n:s}", json_string(text_of(name)), cases | std::views::transform([&](const material_case& held) {
                                                return std::string_view{held.name}.substr(prefix.size());
                                            }))
                                                                    : std::format("is {}, no number", json_string(text_of(name))));
    }

    auto set(const Record_definition& part, const material_parameter& control, const Record_slice& spot, const std::string& place, id value) -> std::expected<void, Refusal> {
        const auto size = material_scalar_size(control.scalar);
        const auto lanes = spot.size / size;
        NSDictionary<NSString*, id>* const law = as<NSDictionary*>(value);
        NSArray* const row = lanes > 1U ? as<NSArray*>(value) : nil;
        const auto lane = [&](std::size_t index, id item) {
            const auto path = std::format("{}[{}]", spot.path, index);
            const auto at = std::format("{}[{}]", place, index);
            return index < lanes ? set(part, control, {.path = path, .offset = spot.offset + index * size, .size = size}, at, item) : refused(at, "is no lane");
        };
        const auto fixed = [&] -> std::expected<void, Refusal> {
            return number(value, place, control.scalar).transform([&](double held) { graphics::materials::store(std::span{stage.record}.subspan(spot.offset), control.scalar, held); });
        };
        const auto replace = [&] {
            release(spot);
            return law != nil                    ? vary(law, control, spot, place)
                   : lanes > 1U                  ? refused(place, std::format("needs {} numbers, not {}", lanes, shown(value)))
                   : as<NSString*>(value) != nil ? choose(part, control, spot, place, value)
                                                 : fixed();
        };
        const auto changes = pairs(law);
        return value == NSNull.null                                                     ? restore(spot, place)
               : lanes > 1U && !changes.empty() && changes.front().key.starts_with('[') ? each(changes, [&](const Json_member& item) { return lane(index_of(item.key), item.value); })
               : row == nil                                                             ? replace()
               : row.count != lanes && !(control.color != 0U && row.count + 1U == lanes)
                   ? refused(place, std::format("needs {} numbers, not {}", lanes, shown(value)))
                   : each(std::views::indices(std::size_t{row.count}), [&](std::size_t index) { return lane(index, row[index]); });
    }

    // --- [RECORDS]

    auto carry(const Design_stage& from, const Record_slice& source, const Record_slice& into) -> void {
        std::ranges::copy(std::span{from.record}.subspan(source.offset, source.size), std::span{stage.record}.subspan(into.offset).begin());
        stage.names.merge(rebased(from.names, source.path, into.path));
        stage.bases.merge(rebased(from.bases, source.path, into.path, true));
        stage.sources.merge(rebased(from.sources, source.path, into.path, true));
        const auto held_there = std::views::filter([&](const Field_binding& held) { return held.control.offset >= source.offset && held.control.offset < source.offset + source.size; });
        std::ranges::for_each(from.varied | held_there, [&](Field_binding held) {
            held.control.offset = static_cast<std::uint32_t>(into.offset + (held.control.offset - source.offset));
            stage.varied.push_back(std::move(held));
        });
    }

    auto entries(const Record_field& field, const std::string& path, std::size_t offset, const std::string& place, id value) -> std::expected<void, Refusal> {
        const auto spots = field.members | std::views::transform([&](const material_member* member) {
            return Record_slice{.path = joined(path, member->path), .offset = offset + member->offset, .size = size_of(*member)};
        }) | std::ranges::to<std::vector>();
        const auto& part = *library.get().record(field.members.front()->part);
        const Record_slice all{.path = joined(path, field.key), .offset = spots.front().offset, .size = spots.back().offset + spots.back().size - spots.front().offset};
        auto* const list = as<NSArray*>(value);
        NSDictionary<NSString*, id>* const changes = as<NSDictionary*>(value);
        const auto called = [](const std::map<std::string, std::string>& names, const Record_slice& spot) static {
            const auto found = names.find(spot.path);
            return found != names.end() ? found->second : std::string{};
        };
        const auto change = [&](const Json_member& row) {
            const auto at = joined(place, row.key);
            const auto found = std::ranges::find_if(spots, [&](const Record_slice& spot) { return called(stage.names, spot) == row.key || spot.path.substr(all.path.size()) == row.key; });
            return found != spots.end() ? state(part, *found, at, row.value) : refused(at, "is no entry");
        };
        const auto replace_entries = [&] {
            const Design_stage before = stage;
            clear(all);
            return each(std::views::indices(std::size_t{list.count}), [&](std::size_t index) -> std::expected<void, Refusal> {
                NSDictionary<NSString*, id>* const entry = as<NSDictionary*>(list[index]);
                auto* const stated = as<NSString*>(entry[@"name"]);
                const auto name = text_of(stated);
                const auto at = stated != nil ? joined(place, name) : std::format("{}[{}]", place, index);
                const auto same = std::views::filter([&](const Record_slice& spot) { return !name.empty() && called(before.names, spot) == name; });
                const bool twice = !name.empty() && std::ranges::any_of(spots, [&](const Record_slice& spot) { return called(stage.names, spot) == name; });
                const auto build = [&] {
                    std::ranges::for_each(spots | same | std::views::take(1), [&](const Record_slice& spot) { carry(before, spot, spots[index]); });
                    stage.names.merge(name.empty() ? std::map<std::string, std::string>{} : std::map<std::string, std::string>{{spots[index].path, name}});
                    return state(part, spots[index], at, without(entry, entry_keys));
                };
                return as<NSString*>(list[index]) != nil       ? state(part, spots[index], at, list[index])
                       : entry == nil                          ? refused(at, std::format("is {}, no entry", shown(list[index])))
                       : entry[@"name"] != nil && name.empty() ? refused(std::format("{}[{}].name", place, index), "needs a nonempty entry name")
                       : twice                                 ? refused(at, "stands there twice")
                                                               : build();
            });
        };
        return value == NSNull.null        ? restore(all, place)
               : changes != nil            ? each(pairs(changes), change)
               : list == nil               ? refused(place, "is no list of entries")
               : list.count > spots.size() ? refused(place, std::format("has {} entries, {} fit", list.count, spots.size()))
                                           : replace_entries();
    }

    auto give(const Record_definition& part, const Record_field& field, const std::string& path, std::size_t offset, const std::string& place, id value) -> std::expected<void, Refusal> {
        const auto spot = [&](const material_parameter& control) {
            return Record_slice{.path = joined(path, control.path), .offset = offset + control.offset, .size = std::size_t{control.lanes} * material_scalar_size(control.scalar)};
        };
        const auto single = [&] {
            const auto& member = *field.members.front();
            return state(*library.get().record(member.part), {.path = joined(path, member.path), .offset = offset + member.offset, .size = size_of(member)}, place, value);
        };
        const auto row = [&] -> std::expected<void, Refusal> {
            auto* const list = as<NSArray*>(value);
            const auto first = spot(*field.controls.front());
            const auto last = spot(*field.controls.back());
            const auto element = [&](std::size_t index, id item) {
                return index < field.controls.size() ? set(part, *field.controls[index], spot(*field.controls[index]), std::format("{}[{}]", place, index), item) : refused(place, "is no entry");
            };
            const Record_slice all{.path = joined(path, field.key), .offset = first.offset, .size = last.offset + last.size - first.offset};
            const auto replaced = [&] {
                clear(all);
                return each(std::views::indices(std::size_t{list.count}), [&](std::size_t index) { return element(index, list[index]); });
            };
            NSDictionary<NSString*, id>* const changes = as<NSDictionary*>(value);
            return value == NSNull.null                                ? restore(all, place)
                   : changes != nil                                    ? each(pairs(changes), [&](const Json_member& item) { return element(index_of(item.key), item.value); })
                   : list == nil || list.count > field.controls.size() ? refused(place, std::format("needs a list of at most {}, not {}", field.controls.size(), shown(value)))
                                                                       : replaced();
        };
        return !field.members.empty() ? field.many ? entries(field, path, offset, place, value) : single()
               : field.many           ? row()
                                      : set(part, *field.controls.front(), spot(*field.controls.front()), place, value);
    }

    auto state(const Record_definition& part, const Record_slice& spot, const std::string& place, id value) -> std::expected<void, Refusal> {
        NSDictionary<NSString*, id>* const stated = as<NSString*>(value) != nil ? @{@"base" : value} : as<NSDictionary*>(value);
        const auto members = fields_of(part);
        const auto change = [&](const Json_member& row) {
            const auto found = std::ranges::find(members, row.key, &Record_field::key);
            const auto at = joined(place, row.key);
            return found != members.end() ? give(part, *found, spot.path, spot.offset, at, row.value) : refused(at, std::format("is no field of {}", part.name));
        };
        auto* const source = as<NSString*>(stated[@"source"]);
        const auto changes = [&] {
            std::ranges::for_each(graphics::scheduling::filled(source), [&](NSString* text) { stage.sources.insert_or_assign(spot.path, text_of(text)); });
            return each(pairs(without(stated, base_keys)), change);
        };
        return value == NSNull.null                        ? restore(spot, place)
               : stated == nil                             ? refused(place, std::format("is {}, neither a preset nor an object", shown(value)))
               : stated[@"source"] != nil && source == nil ? refused(joined(place, "source"), "is no text")
               : stated[@"base"] != nil                    ? stand(part, spot, place, stated[@"base"]).and_then(changes)
                                                           : changes();
    }

    auto settle() -> std::expected<void, Refusal> {
        return each(wanted, [&](const Entry_reference& held) {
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
            const auto name = [&] -> std::expected<void, Refusal> {
                graphics::materials::store(std::span{stage.record}.subspan(held.offset), held.scalar, static_cast<double>(index_of(found->first.substr(found->first.rfind('[')))));
                return {};
            };
            return found != stage.names.end() ? name() : refused(held.place, std::format("names {}, no entry around it", held.name));
        });
    }

    auto read(const std::string& place, id value) -> std::expected<void, Refusal> {
        return state(whole, {.path = {}, .offset = 0U, .size = whole.get().size}, place, value).and_then([&] { return settle(); });
    }
};

auto checked(const Library& library, const Design_stage& stage, const std::string& place) -> std::expected<void, Refusal> {
    const auto& listed = *library.listing(stage.stage);
    const auto varying = stage.varied | std::views::transform(&Field_binding::control) | std::ranges::to<std::vector>();
    return library.controls(listed, varying).transform_error([&](Failure held) { return Refusal{std::move(held), place}; }).and_then([&] {
        const auto broken = graphics::materials::broken(listed, stage.record, varying);
        const auto outside = [&] {
            const auto driver =
                std::ranges::find_if(varying, [&](const material_varying& control) { return control.offset >= broken->offset && control.offset < graphics::materials::end_of(*broken); });
            const bool held = driver != varying.end();
            const auto fixed = std::views::indices(std::size_t{broken->lanes})
                               | std::views::transform([&](std::size_t lane) { return written(static_cast<float>(graphics::materials::loaded(stage.record, *broken, lane))); });
            const auto values = held ? std::format("{} to {}", written(driver->least.x), written(driver->most.x)) : std::format("{:n:s}", fixed);
            return refused(joined(place, place_of(stage, broken->path)), std::format("{} {}, outside {} to {}", held ? "varies over" : "is", values, broken->least, broken->most));
        };
        return broken ? std::expected<void, Refusal>{outside()} : std::expected<void, Refusal>{};
    });
}

struct Stage_decoder {
    std::reference_wrapper<const Library> library;
    std::reference_wrapper<const std::map<std::string, Field_binding>> fields;
    std::vector<Design_stage> stages{};

    auto named(const std::string& name) const -> std::uint32_t {
        const auto found = std::ranges::find_if(stages, [&](const Design_stage& stage) { return !name.empty() && stage.name == name; });
        return found != stages.end() ? static_cast<std::uint32_t>(std::ranges::distance(stages.begin(), found) + 1) : 0U;
    }

    auto listed(const std::string& name) const -> std::optional<const Record_definition&> {
        return library.get().listing(name).or_else([&] { return library.get().listing("material_" + name); });
    }

    auto surface(id _Nullable value, std::uint32_t absent, const std::string& place) -> std::expected<std::uint32_t, Refusal> {
        auto* const list = as<NSArray*>(value);
        const auto held = named(text_of(as<NSString*>(value)));
        return value == nil  ? std::expected<std::uint32_t, Refusal>{absent}
               : list != nil ? decode_chain(list, 0U, place)
               : held != 0U  ? std::expected<std::uint32_t, Refusal>{held}
                             : refused(place, std::format("is {}, no surface an earlier stage made", shown(value)));
    }

    auto stage(id value, std::uint32_t before, const std::string& place) -> std::expected<std::uint32_t, Refusal> {
        NSDictionary<NSString*, id>* const node = as<NSDictionary*>(value);
        const auto known = listed(text_of(as<NSString*>(node[@"stage"])));
        const auto name = text_of(as<NSString*>(node[@"name"]));
        const auto made = [&](std::uint32_t start, std::uint32_t second) {
            Design_stage held{.stage = known->name, .record = std::vector<std::byte>(known->size), .name = name, .before = start, .second = second, .place = place, .on = node[@"on"] != nil};
            Record_decoder reader{.library = library, .stage = std::move(held), .whole = *known, .fields = fields};
            return named(name) != 0U                           ? refused(joined(place, "name"), std::format("is {}, which an earlier stage has", json_string(name)))
                   : (known->surfaces == 2U) != (second != 0U) ? refused(place, known->surfaces == 2U ? "joins two surfaces and states no with" : "takes one surface and states a with")
                                                               : reader.read(place, without(node, stage_keys)).and_then([&] { return checked(library, reader.stage, place); }).transform([&] {
                                                                     stages.push_back(std::move(reader.stage));
                                                                     return static_cast<std::uint32_t>(stages.size());
                                                                 });
        };
        return node == nil ? refused(place, "is no stage")
               : !known    ? refused(joined(place, "stage"), std::format("is {}, in no opened listing", node[@"stage"] != nil ? shown(node[@"stage"]) : "missing"), Cause::missing)
               : node[@"name"] != nil && name.empty()
                   ? refused(joined(place, "name"), "takes a nonempty surface name")
                   : surface(node[@"on"], before, joined(place, "on")).and_then([&](std::uint32_t start) {
                         return surface(node[@"with"], 0U, joined(place, "with")).and_then([&](std::uint32_t second) -> std::expected<std::uint32_t, Refusal> { return made(start, second); });
                     });
    }

    auto decode_chain(NSArray* list, std::uint32_t start, const std::string& place) -> std::expected<std::uint32_t, Refusal> {
        std::uint32_t last = start;
        return each(std::views::indices(std::size_t{list.count}), [&](std::size_t index) {
            return stage(list[index], last, std::format("{}[{}]", place, index)).transform([&](std::uint32_t made) { last = made; });
        }).transform([&] { return last; });
    }
};

// --- [ENCODING]

auto block(char open, const std::vector<std::string>& items, char close, std::size_t indent) -> std::string {
    const auto whole = std::format("{}{:n:s}{}", open, items, close);
    const auto margin = std::string(indent + step, ' ');
    const auto rows = [&] {
        return std::format("{}\n{}{}\n{}{}", open, margin, items | std::views::join_with(std::format(",\n{}", margin)) | std::ranges::to<std::string>(), std::string(indent, ' '), close);
    };
    return whole.contains('\n') || indent + whole.size() > widest_line ? rows() : whole;
}

auto stated(const std::string& key, const std::string& value) -> std::string { return std::format("{}: {}", json_string(key), value); }

auto given(bool held, const std::string& key, std::invocable auto value) -> std::vector<std::string> { return held ? std::vector{stated(key, value())} : std::vector<std::string>{}; }

struct Record_encoder {
    std::reference_wrapper<const Library> library;
    std::reference_wrapper<const Design_stage> stage;

    static auto field(const Library& library, const Field_binding& varied, std::size_t indent) -> std::string {
        const auto& held = varied.control.field;
        const auto kind = std::ranges::find(library.kinds, held.kind, &std::pair<const std::string, material_field_kind>::second);
        const auto property = std::ranges::find(library.channels, held.property, &material_channel::property);
        const auto* const lane = std::ranges::find(shared_lanes, held.lane, &std::pair<const char*, std::uint32_t>::second);
        const auto* const space = std::ranges::find(field_spaces, held.space, &std::pair<const char*, material_field_space>::second);
        std::vector<std::string> rows{stated("kind", json_string(kind != library.kinds.end() ? kind->first : std::string{}))};
        const auto add = [&](bool stands, const char* key, const auto& value) { rows.append_range(given(stands, key, value)); };
        const auto real = [&](const char* key, float value) { add(std::is_neq(value <=> 0.0F), key, [&] { return written(value); }); };
        const auto whole = [&](const char* key, std::uint32_t value) { add(value != 0U, key, [&] { return std::to_string(value); }); };
        add(held.kind == material_field_kind_image, "image", [&] { return json_string(varied.path); });
        add((held.kind == material_field_kind_property || held.kind == material_field_kind_identity) && property != library.channels.end(), "property", [&] { return json_string(property->name); });
        add(held.lane != 0U, "lane", [&] { return lane != shared_lanes.end() ? json_string(lane->first) : std::to_string(held.lane); });
        add(space != field_spaces.end() && held.space != material_field_space_automatic, "space", [&] { return json_string(space->first); });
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

    auto varied(const Field_binding& held, std::size_t first, std::size_t lanes, std::size_t indent) const -> std::string {
        const auto ends = [&](const packed_float4& end) {
            const auto values = std::views::indices(lanes) | std::views::transform([&](std::size_t lane) { return written(end[first + lane]); }) | std::ranges::to<std::vector>();
            return lanes == 1U ? values.front() : block('[', values, ']', indent);
        };
        Field_binding single = held;
        const bool splits = held.control.field.lane == material_field_lane_each && lanes < held.control.lanes;
        single.control.field.lane = splits ? static_cast<std::uint32_t>(first) : held.control.field.lane;
        const auto law = held.reference.empty() ? field(library, single, indent + step) : json_string(held.reference);
        std::vector<std::string> rows{stated("least", ends(held.control.least)), stated("most", ends(held.control.most)), stated("field", law)};
        rows.append_range(given(!held.reference.empty() && (held.lane || splits), "lane", [&] { return std::to_string(single.control.field.lane); }));
        return block('{', rows, '}', indent);
    }

    auto value(const Record_definition& listed, const material_parameter& control, std::size_t offset, std::size_t indent) const -> std::string {
        const auto at = offset + control.offset;
        const auto size = material_scalar_size(control.scalar);
        const auto prefix = listed.enumerations[static_cast<std::size_t>(std::ranges::distance(listed.parameters.data(), &control))].size() + 1U;
        const auto cases = viewed(control.cases, control.case_count);
        const auto over = [&](std::size_t lane) {
            return std::ranges::find_if(
                stage.get().varied, [&](const Field_binding& held) { return held.control.offset <= at + lane * size && at + lane * size < graphics::materials::end_of(held.control); });
        };
        const auto fixed = [&](std::size_t lane) {
            const auto found = graphics::materials::loaded(std::span{stage.get().record}.subspan(offset), control, lane);
            const auto choice = std::ranges::find_if(cases, [&](const material_case& held) { return std::is_eq(static_cast<double>(held.value) <=> found); });
            return choice != cases.end()                       ? json_string(std::string{choice->name}.substr(prefix))
                   : control.scalar == material_scalar_float32 ? written(static_cast<float>(found))
                                                               : std::format("{:.0f}", found);
        };
        const auto lane = [&](std::size_t index) {
            const auto held = over(index);
            return held != stage.get().varied.end() ? varied(*held, (at + index * size - held->control.offset) / size, 1U, indent + step) : fixed(index);
        };
        const auto first = over(0U);
        const bool whole = first != stage.get().varied.end() && first->control.offset == at && first->control.lanes == control.lanes;
        return whole                 ? varied(*first, 0U, control.lanes, indent)
               : control.lanes == 1U ? lane(0U)
                                     : block('[', std::views::indices(std::size_t{control.lanes}) | std::views::transform(lane) | std::ranges::to<std::vector>(), ']', indent);
    }

    auto rows(const Record_definition& listed, std::size_t offset, const std::string& path, std::size_t indent) const -> std::vector<std::string> {
        const auto base = stage.get().bases.find(path);
        const auto part = [&](const material_member& member, std::size_t depth) {
            const auto at = joined(path, member.path);
            const auto name = stage.get().names.find(at);
            auto made = name != stage.get().names.end() ? std::vector{stated("name", json_string(name->second))} : std::vector<std::string>{};
            made.append_range(rows(*library.get().record(member.part), offset + member.offset, at, depth));
            return block('{', made, '}', depth);
        };
        const auto used = [&](const material_member* member) {
            const auto at = joined(path, member->path);
            const auto bytes = std::span{stage.get().record}.subspan(offset + member->offset, library.get().record(member->part)->size);
            const auto within = [&](const auto& entry) { return entry.first == at || inside(entry.first, at); };
            const auto driven = [&](const Field_binding& held) { return held.control.offset >= offset + member->offset && held.control.offset < offset + member->offset + bytes.size(); };
            return std::ranges::any_of(stage.get().names, within) || std::ranges::any_of(stage.get().bases, within) || std::ranges::any_of(stage.get().sources, within)
                   || std::ranges::any_of(stage.get().varied, driven) || std::ranges::any_of(bytes, [](std::byte held) static { return held != std::byte{}; });
        };
        const auto list = [&](const Record_field& field) {
            const auto last = std::ranges::find_last_if(field.members, used);
            const auto count = last.empty() ? 0L : std::ranges::distance(field.members.begin(), last.begin()) + 1L;
            return block('[',
                field.members | std::views::take(count) | std::views::transform([&](const material_member* member) { return part(*member, indent + step); }) | std::ranges::to<std::vector>(),
                ']',
                indent);
        };
        const auto row = [&](const Record_field& field) {
            return block('[',
                field.controls | std::views::transform([&](const material_parameter* control) { return value(listed, *control, offset, indent + step); }) | std::ranges::to<std::vector>(),
                ']',
                indent);
        };
        auto made = base != stage.get().bases.end() ? std::vector{stated("base", json_string(base->second))} : std::vector<std::string>{};
        const auto source = stage.get().sources.find(path);
        made.append_range(given(source != stage.get().sources.end(), "source", [&] { return json_string(source->second); }));
        made.append_range(fields_of(listed) | std::views::transform([&](const Record_field& field) {
            return stated(field.key,
                !field.members.empty() ? field.many ? list(field) : part(*field.members.front(), indent)
                : field.many           ? row(field)
                                       : value(listed, *field.controls.front(), offset, indent));
        }));
        return made;
    }
};

// --- [DOCUMENTS]

auto assemble_design(const Library& library, std::vector<Design_stage> stages, std::size_t formed, std::map<std::string, Field_binding> fields = {}, std::string source = {})
    -> std::unique_ptr<material_design> {
    std::map<std::string, std::vector<const Design_stage*>> chains{};
    std::ranges::for_each(stages, [&](const Design_stage& stage) { chains[stage.place.substr(0U, stage.place.rfind('['))].push_back(&stage); });
    const auto chain = [&](this const auto& self, std::span<const Design_stage* const> branch, std::size_t indent) -> std::string {
        const auto record = [&](const Design_stage* stage) {
            const auto surface = [&](const std::string& key, std::uint32_t node) {
                const auto found = chains.find(joined(stage->place, key));
                return found != chains.end() ? self(found->second, indent + step) : node == 0U ? std::string{"[]"} : json_string(stages[node - 1U].name);
            };
            const auto& listed = *library.listing(stage->stage);
            const auto name = stage->stage.starts_with("material_") ? stage->stage.substr(std::string_view{"material_"}.size()) : stage->stage;
            std::vector<std::string> rows{stated("stage", json_string(name))};
            rows.append_range(given(!stage->name.empty(), "name", [&] { return json_string(stage->name); }));
            rows.append_range(given(stage->on, "on", [&] { return surface("on", stage->before); }));
            rows.append_range(given(stage->second != 0U, "with", [&] { return surface("with", stage->second); }));
            rows.append_range(Record_encoder{.library = library, .stage = *stage}.rows(listed, 0U, {}, indent + step));
            return block('{', rows, '}', indent + step);
        };
        return block('[', branch | std::views::transform(record) | std::ranges::to<std::vector>(), ']', indent);
    };
    std::vector<std::string> rows{stated("formed", chain(chains["formed"], step))};
    const auto weathered = chains.find("weathered");
    rows.append_range(given(weathered != chains.end(), "weathered", [&] { return chain(weathered->second, step); }));
    rows.append_range(given(!fields.empty(), "fields", [&] {
        const auto named = fields | std::views::transform([&](const auto& field) { return stated(field.first, Record_encoder::field(library, field.second, step * 2U)); });
        return block('{', named | std::ranges::to<std::vector>(), '}', step);
    }));
    rows.append_range(given(!source.empty(), "source", [&] { return json_string(source); }));
    auto text = block('{', rows, '}', 0U) + "\n";
    return std::make_unique<material_design>(library, std::move(stages), formed, std::move(text), std::move(fields), std::move(source));
}

// --- [EDITING]

auto decode_design(const Library& library, id value) -> std::expected<std::unique_ptr<material_design>, Refusal> {
    NSDictionary<NSString*, id>* const document = as<NSDictionary*>(value);
    auto* const formed = as<NSArray*>(document[@"formed"]);
    auto* const weathered = as<NSArray*>(document[@"weathered"]);
    auto* const laws = as<NSDictionary<NSString*, id>*>(document[@"fields"]);
    auto* const source = as<NSString*>(document[@"source"]);
    const auto strays = pairs(without(document != nil ? document : @{}, design_keys));
    std::map<std::string, Field_binding> fields{};
    Stage_decoder chain{.library = library, .fields = fields};
    const auto named = [&] {
        return each(pairs(laws != nil ? laws : @{}), [&](const Json_member& row) -> std::expected<void, Refusal> {
            auto* const law = as<NSDictionary<NSString*, id>*>(row.value);
            const auto place = joined("fields", row.key);
            Field_binding made{};
            return law == nil || row.key.empty() ? refused(place, "takes a named field object")
                                                 : Record_decoder::field(library, law, place, made).transform([&] { fields.emplace(row.key, std::move(made)); });
        });
    };
    return document == nil                                     ? refused({}, "is no object")
           : !strays.empty()                                   ? refused(strays.front().key, "is no part of a design")
           : formed.count == 0U                                ? refused("formed", "is no list of stages")
           : document[@"weathered"] != nil && weathered == nil ? refused("weathered", "is no list of stages")
           : document[@"fields"] != nil && laws == nil         ? refused("fields", "is no object")
           : document[@"source"] != nil && source == nil       ? refused("source", "is no text")
                                                               : named().and_then([&] { return chain.decode_chain(formed, 0U, "formed"); }).and_then([&](std::uint32_t last) {
                                                               return chain.decode_chain(weathered, last, "weathered").transform([&](std::uint32_t) {
                                                                   return assemble_design(library, std::move(chain.stages), last, std::move(fields), text_of(source));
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

auto edit_document(const material_design& design, const std::string& place, id value) -> std::expected<std::unique_ptr<material_design>, Refusal> {
    const auto steps = tokens(place);
    return parsed(design.text).and_then([&](id root) {
        const auto down = [](id held, const std::string& token) static -> id {
            auto* const list = as<NSArray*>(held);
            auto* const key = key_of(token);
            const auto index = token.starts_with('[') ? index_of(token) : [list indexOfObjectPassingTest:^BOOL(id entry, NSUInteger, BOOL*) {
                auto* const name = as<NSString*>(as<NSDictionary*>(entry)[@"name"]);
                return [name isEqualToString:key];
            }];
            return list != nil ? index < list.count ? list[index] : nil : as<NSDictionary*>(held)[key];
        };
        const auto replace = [&] {
            const bool removed = value == NSNull.null;
            const bool indexed = steps.back().starts_with('[');
            const auto prefix = std::span{steps}.first(steps.size() - 1U);
            const id parent = std::ranges::fold_left(prefix, root, down);
            const auto at = key_of(steps.back());
            const auto apply = [&] { return decode_design(*design.library, root); };
            const auto absent = [&] { return refused(place, "is no place of the design"); };
            const auto keyed = [&] -> std::expected<std::unique_ptr<material_design>, Refusal> {
                auto* const record = as<NSMutableDictionary<NSString*, id>*>(parent);
                const auto write = [&] {
                    removed ? [record removeObjectForKey:at] : [record setObject:value forKey:at];
                    return apply();
                };
                return record == nil ? absent() : write();
            };
            const auto listed = [&] -> std::expected<std::unique_ptr<material_design>, Refusal> {
                auto* const list = as<NSMutableArray*>(parent);
                const auto index = index_of(steps.back());
                const auto create = [&] -> std::expected<std::unique_ptr<material_design>, Refusal> {
                    const id record = std::ranges::fold_left(prefix.first(prefix.size() - 1U), root, down);
                    auto* const object = as<NSMutableDictionary<NSString*, id>*>(record);
                    const auto key = key_of(prefix.back());
                    const auto write = [&] {
                        [object setObject:@[ value ] forKey:key];
                        return apply();
                    };
                    return object != nil && object[key] == nil ? write() : absent();
                };
                const auto write = [&] {
                    removed ? [list removeObjectAtIndex:index] : index == list.count ? [list addObject:value] : [list replaceObjectAtIndex:index withObject:value];
                    return apply();
                };
                return list != nil && index <= list.count && (!removed || index < list.count) ? write() : parent == nil && index == 0U && !removed && !prefix.empty() ? create() : absent();
            };
            return indexed ? listed() : keyed();
        };
        return steps.empty() ? refused(place, "is no place of the design") : replace();
    });
}

auto edit_design(const material_design& design, const std::string& place, id value) -> std::expected<std::unique_ptr<material_design>, Refusal> {
    const auto holds = [&](const Design_stage& stage) { return !stage.place.empty() && (stage.place == place || inside(place, stage.place)); };
    const auto held = std::ranges::max_element(design.stages, {}, [&](const Design_stage& stage) { return holds(stage) ? stage.place.size() : 0U; });
    const auto steps = held != design.stages.end() && holds(*held) ? tokens(std::string_view{place}.substr(held->place.size())) : std::vector<std::string>{};
    auto* const record = as<NSDictionary*>(value);
    const auto component = [&](const material_parameter& control) {
        const auto nested = [&](const std::string& path) {
            const auto at = joined(held->place, path);
            return inside(place, at) && std::string_view{place}.substr(at.size()).contains('.');
        };
        return nested(control.path) || (!held->names.empty() && nested(place_of(*held, control.path)));
    };
    const bool rename = steps.size() == 1U && steps.front() == "name" && value != NSNull.null;
    const bool structure =
        steps.empty()
            ? record[@"stage"] != nil || value == NSNull.null
            : !rename && (std::ranges::contains(stage_keys, steps.front()) || steps.back() == "name" || steps.back() == "source" || (steps.back().starts_with('[') && record[@"name"] != nil));
    const bool edit_structure = held == design.stages.end() || !holds(*held) || structure || std::ranges::any_of(design.library->listing(held->stage)->parameters, component);
    const auto changed = [&] {
        const id nested = std::ranges::fold_left(steps | std::views::reverse, value, [](id inner, const std::string& key) static -> id { return @{key_of(key) : inner}; });
        Record_decoder reader{.library = *design.library, .stage = *held, .whole = *design.library->listing(held->stage), .fields = design.fields};
        const auto named = [&] -> std::expected<void, Refusal> {
            reader.stage.name = text_of(as<NSString*>(value));
            return reader.stage.name.empty()                                                                                         ? refused(place, "takes a nonempty surface name")
                   : reader.stage.name != held->name && std::ranges::contains(design.stages, reader.stage.name, &Design_stage::name) ? refused(place, "names another surface")
                                                                                                                                     : std::expected<void, Refusal>{};
        };
        const auto carried = [&] {
            auto stages = design.stages;
            stages[static_cast<std::size_t>(std::ranges::distance(design.stages.begin(), held))] = std::move(reader.stage);
            return assemble_design(*design.library, std::move(stages), design.formed, design.fields, design.source);
        };
        return (rename ? named() : reader.read(held->place, nested).and_then([&] { return checked(*design.library, reader.stage, held->place); })).transform(carried);
    };
    return edit_structure ? edit_document(design, place, value) : changed();
}

auto design_from_graph(const Library& library, const material_graph& graph, std::span<const material_image> images) -> std::expected<std::unique_ptr<material_design>, Refusal> {
    const auto nodes = viewed(graph.nodes, graph.count);
    const auto formed = graph.formed > 0U ? graph.formed : nodes.size();
    std::vector<Design_stage> stages{};
    stages.reserve(nodes.size());
    const auto stage = [&](std::size_t index) -> std::expected<void, Refusal> {
        auto node = graphics::materials::kept(nodes[index]);
        const auto place = index < formed ? std::format("formed[{}]", index) : std::format("weathered[{}]", index - formed);
        const auto listed = library.listing(node.stage);
        const auto preset = listed && !node.base.empty() ? listed->preset(node.base) : std::nullopt;
        const auto keep = [&] {
            stages.push_back({
                .stage = std::move(node.stage),
                .record = std::move(node.record),
                .name = std::move(node.name),
                .before = node.before,
                .second = node.second,
                .names = nodes[index].entries == nullptr && preset ? graphics::materials::named(viewed(preset->entries, preset->entry_count)) : std::move(node.names),
                .bases = node.base.empty() ? std::map<std::string, std::string>{} : std::map<std::string, std::string>{{{}, node.base}},
                .varied = node.varying | std::views::transform([](material_varying control) static {
                    control.field.image = nullptr;
                    return Field_binding{.control = control};
                }) | std::ranges::to<std::vector>(),
                .place = place,
                .on = node.before != index,
            });
            return checked(library, stages.back(), place);
        };
        return !listed                              ? refused(place, std::format("is {}, in no opened listing", node.stage), Cause::missing)
               : listed->size != node.record.size() ? refused(place, std::format("holds {} bytes, {} has {}", node.record.size(), node.stage, listed->size))
               : node.varying.size() != nodes[index].varying_count || node.names.size() != nodes[index].entry_count ? refused(place, "has missing controls or missing or duplicate entries")
               : node.before > index || node.second > index                                                         ? refused(place, "reads a surface formed after it")
               : (listed->surfaces == 2U) != (node.second != 0U)                                     ? refused(place, listed->surfaces == 2U ? "takes a second surface" : "takes one surface")
               : !node.name.empty() && std::ranges::contains(stages, node.name, &Design_stage::name) ? refused(joined(place, "name"), "names an earlier surface")
               : !node.base.empty() && !preset                                                       ? refused(place, std::format("stands on {}, no preset of {}", node.base, node.stage))
                                                                                                     : keep();
    };
    const auto picture = [&](const material_image& image) -> std::expected<void, Refusal> {
        const auto place = std::format("nodes[{}].varying[{}]", image.node, image.varying);
        const auto bind = [&] -> std::expected<void, Refusal> {
            auto& held = stages[image.node].varied[image.varying];
            const auto store = [&] -> std::expected<void, Refusal> {
                held.path = image.path;
                return {};
            };
            return held.control.field.kind != material_field_kind_image ? refused(place, "follows no image")
                   : !held.path.empty() || *image.path == '\0'          ? refused(place, "takes one nonempty image path")
                                                                        : store();
        };
        return image.node < stages.size() && image.varying < stages[image.node].varied.size() ? bind() : refused(place, "is no varying control");
    };
    const auto document = [&] {
        const auto name = [&](std::uint32_t surface) {
            const auto available = [&](std::uint32_t count) { return !std::ranges::contains(stages, std::format("surface_{}", count), &Design_stage::name); };
            stages[surface - 1U].name = std::format("surface_{}", *std::ranges::find_if(std::views::iota(surface), available));
        };
        std::ranges::for_each(stages, [&](const Design_stage& held) {
            const std::array sources{held.on ? held.before : 0U, held.second};
            const auto unnamed = [&](std::uint32_t surface) { return surface != 0U && stages[surface - 1U].name.empty(); };
            std::ranges::for_each(sources | std::views::filter(unnamed), name);
        });
        return assemble_design(library, std::move(stages), formed);
    };
    return nodes.empty() || formed > nodes.size() || !std::in_range<std::uint32_t>(nodes.size())
               ? refused({}, "holds no stage, too many stages, or measures relief on one it does not hold")
               : each(std::views::indices(nodes.size()), stage).and_then([&] { return each(images, picture); }).transform(document);
}

auto build_graph_nodes(const std::vector<Design_stage>& stages) -> std::vector<graphics::materials::Node> {
    return stages | std::views::transform([](const Design_stage& stage) static {
        const auto base = stage.bases.find({});
        return graphics::materials::Node{
            .stage = stage.stage,
            .record = stage.record,
            .varying = stage.varied | std::views::transform(&Field_binding::control) | std::ranges::to<std::vector>(),
            .before = stage.before,
            .second = stage.second,
            .base = base != stage.bases.end() ? base->second : std::string{},
            .name = stage.name,
            .names = stage.names,
        };
    }) | std::ranges::to<std::vector>();
}

constexpr auto kept = [](material_design* _Nullable* _Nonnull into) static { return [into](std::unique_ptr<material_design> made) { *into = made.release(); }; };

}

material_design::material_design(const Library& held, std::vector<Design_stage> made, std::size_t relieved, std::string written, std::map<std::string, Field_binding> named, std::string origin)
    : library{held.shared_from_this()},
      stages{std::move(made)},
      formed{relieved},
      text{std::move(written)},
      fields{std::move(named)},
      source{std::move(origin)},
      surfaces{build_graph_nodes(stages), formed} {
    std::ranges::for_each(std::views::indices(stages.size()), [&](std::size_t node) {
        const auto& varied = stages[node].varied;
        const auto pictured = std::views::filter([&](std::size_t varying) { return varied[varying].control.field.kind == material_field_kind_image; });
        std::ranges::for_each(std::views::indices(varied.size()) | pictured, [&](std::size_t varying) { images.push_back({.path = varied[varying].path.c_str(), .node = node, .varying = varying}); });
    });
}

// --- [DESIGN]

auto material_design_read(const material_library* library, const char* text, size_t size, material_design* _Nullable* _Nonnull design, const material_error* _Nullable* _Nullable error) noexcept
    -> material_status {
    return answered(target_of(error), contain([&] -> std::expected<void, Refusal> {
        const auto held = viewed(text, size);
        return parsed({held.data(), held.size()}).and_then([&](id value) { return decode_design(*library->state, value); }).transform(kept(design));
    }));
}

auto material_design_create(const material_library* library,
    const material_graph* graph,
    const material_image* _Nullable images,
    size_t count,
    material_design* _Nullable* _Nonnull design,
    const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return answered(target_of(error), contain([&] -> std::expected<void, Refusal> {
        const auto stated = viewed(images, count);
        return stated.size() == count ? design_from_graph(*library->state, *graph, stated).transform(kept(design)) : refused({}, "names images without their paths");
    }));
}

auto material_design_edit(
    const material_design* design, const char* place, const char* _Nullable value, material_design* _Nullable* _Nonnull changed, const material_error* _Nullable* _Nullable error) noexcept
    -> material_status {
    return answered(target_of(error), contain([&] -> std::expected<void, Refusal> {
        const auto* const stated = value;
        return parsed(stated != nullptr ? stated : "null").and_then([&](id held) { return edit_design(*design, place, held); }).transform(kept(changed));
    }));
}

auto material_design_graph_read(const material_design* design) noexcept -> const material_graph* { return &design->surfaces.graph; }

auto material_design_text_read(const material_design* design) noexcept -> const char* { return design->text.c_str(); }

auto material_design_place_read(const material_design* design, size_t node) noexcept -> const char* { return node < design->stages.size() ? design->stages[node].place.c_str() : ""; }

auto material_design_images_read(const material_design* design, const material_image* _Nullable* _Nonnull images) noexcept -> size_t {
    *images = design->images.data();
    return design->images.size();
}

auto material_design_destroy(material_design* _Nullable design) noexcept -> void { std::default_delete<material_design>{}(design); }

// --- [PROGRAM]

auto material_program_create_design(material_library* library,
    const material_design* design,
    void* _Nullable const* _Nullable textures,
    size_t texture_count,
    material_program* _Nullable* _Nonnull program,
    const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return answered(target_of(error), contain([&] -> std::expected<void, Refusal> {
        const auto textures_by_image = viewed(textures, texture_count);
        const auto absent = std::ranges::find(textures_by_image, nullptr);
        const auto missing = [&] {
            const auto& image = design->images[static_cast<std::size_t>(absent - textures_by_image.begin())];
            return refused(design->stages[image.node].place, std::format("has no texture for {}", image.path), Cause::missing);
        };
        const auto compile = [&] {
            auto nodes = design->surfaces.nodes;
            std::ranges::for_each(std::views::zip(design->images, textures_by_image), [&](const auto& binding) {
                const auto& [image, texture] = binding;
                nodes[image.node].varying[image.varying].field.image = texture;
            });
            return graphics::materials::compile_program(*library->state, std::move(nodes), design->formed)
                .transform([&](auto compiled) { *program = compiled.release(); })
                .transform_error([](Failure held) static { return Refusal{std::move(held)}; });
        };
        return design->library != library->state                                                     ? refused({}, "the design belongs to another material library")
               : texture_count != design->images.size() || textures_by_image.size() != texture_count ? refused({}, "the design takes one texture for each image")
               : absent != textures_by_image.end()                                                   ? missing()
                                                                                                     : compile();
    }));
}
