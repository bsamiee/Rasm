#include "graphics/materials/library.hpp"

#include <cmath>

using graphics::scheduling::Cause;
using graphics::scheduling::each;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::required;

namespace graphics::materials {
namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array scalar_names{
    std::pair{"float32", material_scalar_float32},
    std::pair{"uint32", material_scalar_uint32},
    std::pair{"int32", material_scalar_int32},
    std::pair{"uint16", material_scalar_uint16},
    std::pair{"uint8", material_scalar_uint8}
};
constexpr std::array role_names{
    std::pair{"part", material_role_part},
    std::pair{"substance", material_role_substance},
    std::pair{"finish", material_role_finish},
    std::pair{"wear", material_role_wear},
    std::pair{"join", material_role_join}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [JSON]

auto text(NSDictionary<NSString*, id>* of, NSString* key) -> std::string {
    NSString* const held = of[key];
    return std::string{scheduling::text(held)};
}

auto number(NSNumber* _Nullable held, float absent = 0.0F) -> float { return held != nil ? held.floatValue : absent; }

template <typename Lane>
auto numbers(NSArray<NSNumber*>* _Nullable held) -> std::array<Lane, 4U> {
    std::array<Lane, 4U> values{};
    std::ranges::for_each(std::views::indices(std::min(values.size(), held.count)), [&](std::size_t lane) { values[lane] = static_cast<Lane>(held[lane].doubleValue); });
    return values;
}

auto each_item(NSDictionary<NSString*, id>* of, NSString* key, std::invocable<NSDictionary<NSString*, id>*> auto step) -> void {
    NSArray<NSDictionary<NSString*, id>*>* const held = of[key];
    [held enumerateObjectsUsingBlock:[&](NSDictionary<NSString*, id>* item, NSUInteger, BOOL*) { step(item); }];
}

// --- [LISTING]

template <typename Value, std::size_t Count>
auto coded(const std::array<std::pair<const char*, Value>, Count>& known, const std::string& name) -> Value {
    const auto* const found = std::ranges::find(known, name, &std::pair<const char*, Value>::first);
    return found != known.end() ? found->second : known.front().second;
}

auto written(std::span<std::byte> record, const material_parameter& at, const std::array<double, 4U>& values) -> void {
    std::ranges::for_each(std::views::indices(std::size_t{at.lanes}), [&](std::size_t lane) { store(record.subspan(at.offset + lane * scalar_size(at.scalar)), at.scalar, values[lane]); });
}

auto listed(NSDictionary<NSString*, id>* stage) -> std::expected<std::unique_ptr<Listed>, Failure> {
    const auto whole = [](NSDictionary<NSString*, id>* of, NSString* key) static { return static_cast<std::uint32_t>(number(of[key])); };
    auto made = std::make_unique<Listed>(
        Listed{.name = text(stage, @"name"), .size = whole(stage, @"size"), .surfaces = whole(stage, @"surfaces"), .role = coded(role_names, text(stage, @"role")), .width = number(stage[@"width"])});
    std::string stranger{};
    const auto kept = [&](NSDictionary<NSString*, id>* of, NSString* key) -> const std::string& { return made->text.emplace_back(text(of, key)); };
    each_item(stage, @"parameters", [&](NSDictionary<NSString*, id>* parameter) {
        const auto least = number(parameter[@"least"], -INFINITY);
        const auto most = number(parameter[@"most"], INFINITY);
        auto& cases = made->cases.emplace_back();
        each_item(parameter, @"cases", [&](NSDictionary<NSString*, id>* choice) { cases.push_back({.name = kept(choice, @"name").c_str(), .value = whole(choice, @"value")}); });
        made->enumerations.push_back(text(parameter, @"enumeration"));
        made->parameters.push_back({
            .path = kept(parameter, @"path").c_str(),
            .meaning = kept(parameter, @"meaning").c_str(),
            .code = kept(parameter, @"code").c_str(),
            .unit = static_cast<parameter_unit>(whole(parameter, @"unit")),
            .scalar = coded(scalar_names, text(parameter, @"scalar")),
            .offset = whole(parameter, @"offset"),
            .lanes = whole(parameter, @"lanes"),
            .least = least,
            .most = most,
            .usual_least = number(parameter[@"usual_least"], least),
            .usual_most = number(parameter[@"usual_most"], most),
            .cases = cases.data(),
            .case_count = cases.size(),
            .color = whole(parameter, @"color"),
        });
    });
    each_item(stage, @"parts", [&](NSDictionary<NSString*, id>* member) {
        made->members.push_back({.path = kept(member, @"path").c_str(), .part = kept(member, @"part").c_str(), .offset = whole(member, @"offset")});
    });
    each_item(stage, @"presets", [&](NSDictionary<NSString*, id>* preset) {
        auto& record = made->records.emplace_back(made->size);
        auto& entries = made->entries.emplace_back();
        NSDictionary<NSString*, id>* const values = preset[@"values"];
        NSDictionary<NSString*, id>* const names = preset[@"names"];
        [values enumerateKeysAndObjectsUsingBlock:[&](NSString* path, id value, BOOL*) {
            const auto place = std::ranges::find(made->parameters, scheduling::text(path), [](const material_parameter& parameter) static { return std::string_view{parameter.path}; });
            place != made->parameters.end() ? written(record, *place, numbers<double>(value)) : void(stranger = scheduling::text(path));
        }];
        [names enumerateKeysAndObjectsUsingBlock:[&](NSString* place, id name, BOOL*) {
            entries.push_back({.place = made->text.emplace_back(scheduling::text(place)).c_str(), .name = made->text.emplace_back(scheduling::text(static_cast<NSString*>(name))).c_str()});
        }];
        made->presets.push_back({.name = kept(preset, @"name").c_str(), .record = record.data(), .entries = entries.data(), .entry_count = entries.size()});
    });
    return stranger.empty() ? std::expected<std::unique_ptr<Listed>, Failure>{std::move(made)} : failure(Cause::invalid, made->name + ": a preset sets " + stranger + ", which is no control");
}

}

// --- [RECORDS]

auto Listed::preset(std::string_view wanted) const -> std::optional<const material_preset&> {
    const auto found = std::ranges::find(presets, wanted, [](const material_preset& held) static { return std::string_view{held.name}; });
    return found != presets.end() ? std::optional<const material_preset&>{*found} : std::nullopt;
}

auto named(std::span<const material_entry> entries) -> std::map<std::string, std::string> {
    return entries
           | std::views::transform([](const material_entry& entry) static { return std::pair{std::string{entry.place}, std::string{entry.name}}; })
           | std::ranges::to<std::map<std::string, std::string>>();
}

auto kept(const material_node& node) -> Node {
    const auto stated = [](const auto* held) static { return std::string{held != nullptr ? held : ""}; };
    return {
        .stage = node.stage,
        .record = viewed(static_cast<const std::byte*>(node.record), node.size) | std::ranges::to<std::vector>(),
        .varying = viewed(node.varying, node.varying_count) | std::ranges::to<std::vector>(),
        .before = node.before,
        .second = node.second,
        .base = stated(node.base),
        .name = stated(node.name),
        .names = named(viewed(node.entries, node.entry_count)),
    };
}

auto loaded(std::span<const std::byte> record, const material_parameter& parameter, std::size_t lane) -> double {
    const auto size = scalar_size(parameter.scalar);
    std::array<std::byte, sizeof(float)> word{};
    std::ranges::copy(record.subspan(parameter.offset + lane * size, size), word.begin());
    switch (parameter.scalar) {
    case material_scalar_float32:
        return double{std::bit_cast<float>(word)};
    case material_scalar_int32:
        return std::bit_cast<std::int32_t>(word);
    case material_scalar_uint32:
    case material_scalar_uint16:
    case material_scalar_uint8:
        return std::bit_cast<std::uint32_t>(word);
    }
    __builtin_verbose_trap("material_scalar", "the scalar is no enumerator");
}

auto store(std::span<std::byte> record, material_scalar scalar, double value) -> void {
    const auto word = [&] {
        switch (scalar) {
        case material_scalar_float32:
            return std::bit_cast<std::array<std::byte, sizeof(float)>>(static_cast<float>(value));
        case material_scalar_int32:
            return std::bit_cast<std::array<std::byte, sizeof(float)>>(static_cast<std::int32_t>(value));
        case material_scalar_uint32:
        case material_scalar_uint16:
        case material_scalar_uint8:
            return std::bit_cast<std::array<std::byte, sizeof(float)>>(static_cast<std::uint32_t>(value));
        }
        __builtin_verbose_trap("material_scalar", "the scalar is no enumerator");
    };
    std::ranges::copy(word() | std::views::take(scalar_size(scalar)), record.begin());
}

auto broken(const Listed& stage, std::span<const std::byte> record, std::span<const material_varying> varying) -> std::optional<const material_parameter&> {
    const auto absent = [&](const material_parameter& parameter) {
        const std::string_view path{parameter.path};
        const auto part = path.substr(0U, path.ends_with(']') ? path.size() : path.rfind('.') + 1U);
        const auto empty = [&](const material_parameter& other) {
            const auto end = other.offset + other.lanes * scalar_size(other.scalar);
            const auto drives = [&](const material_varying& control) { return control.offset < end && other.offset < control.offset + control.lanes * sizeof(float); };
            return !std::string_view{other.path}.starts_with(part)
                   || (std::ranges::none_of(varying, drives)
                       && std::ranges::all_of(record.subspan(other.offset, other.lanes * scalar_size(other.scalar)), [](std::byte held) static { return held == std::byte{}; }));
        };
        return !part.empty() && std::ranges::all_of(stage.parameters, empty);
    };
    const auto outside = [&](const material_parameter& parameter) {
        const auto limited = [&](double value) { return std::isfinite(value) && value >= double{parameter.least} && value <= double{parameter.most}; };
        const auto known = [&](double value) {
            return parameter.case_count == 0U
                   || std::ranges::any_of(viewed(parameter.cases, parameter.case_count), [value](const material_case& held) { return std::is_eq(static_cast<double>(held.value) <=> value); });
        };
        const auto fixed = std::ranges::all_of(
            std::views::indices(std::size_t{parameter.lanes}), [&](std::size_t lane) { return limited(loaded(record, parameter, lane)) && known(loaded(record, parameter, lane)); });
        const auto driven = std::ranges::all_of(varying, [&](const material_varying& control) {
            return std::ranges::all_of(std::views::indices(std::size_t{control.lanes}), [&](std::size_t lane) {
                const auto offset = control.offset + lane * sizeof(float);
                const bool apart = offset + sizeof(float) <= parameter.offset || offset >= parameter.offset + parameter.lanes * scalar_size(parameter.scalar);
                return apart || (control.scalar == parameter.scalar && limited(double{control.least[lane]}) && limited(double{control.most[lane]}));
            });
        });
        return !(fixed || absent(parameter)) || !driven;
    };
    const auto found = std::ranges::find_if(stage.parameters, outside);
    return found != stage.parameters.end() ? std::optional<const material_parameter&>{*found} : std::nullopt;
}

}

using graphics::materials::each_item;
using graphics::materials::Listed;
using graphics::materials::listed;
using graphics::materials::number;
using graphics::materials::numbers;
using graphics::materials::text;

// --- [LIBRARY] -------------------------------------------------------------------------

auto material_library::binding(const std::string& kernel, NSUInteger slot) const -> id<MTLBufferBinding> _Nullable {
    NSString* const name = @(kernel.c_str());
    NSArray<id<MTLBinding>>* const none = @[];
    const id<MTLLibrary> holder = machine->pipelines().library(kernel);
    NSArray<id<MTLBinding>>* const bindings = holder != nil ? [holder reflectionForFunctionWithName:name].bindings : none;
    const auto at = [bindings indexOfObjectPassingTest:^BOOL(id<MTLBinding> held, NSUInteger, BOOL*) {
        return held.type == MTLBindingTypeBuffer && held.index == slot;
    }];
    return at != NSNotFound ? static_cast<id<MTLBufferBinding>>(bindings[at]) : nil;
}

auto material_library::open(const material_shaders& source) -> std::expected<void, Failure> {
    const auto* const located = source.path;
    const std::string path{located != nullptr ? located : ""};
    NSData* const stated = [NSData dataWithBytes:source.listing length:source.listing_size];
    NSData* const listing = stated.length > 0U || path.empty() ? stated : [NSData dataWithContentsOfURL:graphics::materials::file_at(path.substr(0U, path.find_last_of('.')) + ".json")];
    const auto staged = [&](NSDictionary<NSString*, id>* stage, NSString* layout) -> std::expected<void, Failure> {
        const auto name = text(stage, @"name");
        const id<MTLLibrary> holder = machine->pipelines().library(name);
        const auto keep = [&] { return listed(stage).transform([&](std::unique_ptr<Listed> made) { listings.push_back(std::move(made)); }); };
        return holder == nil                                   ? failure(Cause::missing, name + " is in no opened shader library")
               : ![holder.functionNames containsObject:layout] ? failure(Cause::unsupported, name + ": the listing was made from other headers than the shader library")
                                                               : keep();
    };
    const auto channelled = [&](NSDictionary<NSString*, id>* row) {
        const auto kept = [&](NSString* key) -> const std::string& { return names.emplace_back(text(row, key)); };
        const auto value = [&](NSString* key) { return number(row[key]); };
        channels.push_back({
            .name = kept(@"name").c_str(),
            .exchange = kept(@"exchange").c_str(),
            .meaning = kept(@"meaning").c_str(),
            .code = kept(@"code").c_str(),
            .property = static_cast<material_property>(value(@"property")),
            .unit = static_cast<parameter_unit>(value(@"unit")),
            .lanes = static_cast<std::uint32_t>(value(@"lanes")),
            .color = static_cast<std::uint32_t>(value(@"color")),
            .least = value(@"least"),
            .most = value(@"most"),
            .unformed = std::bit_cast<simd_float4>(numbers<float>(row[@"unformed"])),
        });
    };
    const auto described = [&](NSDictionary<NSString*, id>* document) {
        NSArray<NSDictionary<NSString*, id>*>* const rows = document[@"stages"];
        NSArray<NSDictionary<NSString*, id>*>* const held = document[@"parts"];
        NSDictionary<NSString*, NSDictionary<NSString*, NSNumber*>*>* const enumerations = document[@"interface"][@"cases"];
        NSString* const layout = [NSString stringWithFormat:@"layout_%@", document[@"digest"]];
        each_item(channels.empty() ? document : @{}, @"channels", channelled);
        [enumerations enumerateKeysAndObjectsUsingBlock:[&](NSString* name, NSDictionary<NSString*, NSNumber*>* values, BOOL*) {
            [values enumerateKeysAndObjectsUsingBlock:[&](NSString* choice, NSNumber* value, BOOL*) {
                cases[std::string{graphics::scheduling::text(name)}].emplace(graphics::scheduling::text(choice), value.unsignedIntValue);
            }];
        }];
        return each(std::views::indices(held.count), [&](NSUInteger part) {
            return listed(held[part]).transform([&](std::unique_ptr<Listed> made) { components.push_back(std::move(made)); });
        }).and_then([&] { return each(std::views::indices(rows.count), [&](NSUInteger row) { return staged(rows[row], layout); }); });
    };
    auto& pipelines = machine->pipelines();
    return (path.empty() ? pipelines.add(graphics::materials::viewed(static_cast<const std::byte*>(source.bytes), source.size)) : pipelines.add(graphics::materials::file_at(path))).and_then([&] {
        NSError* error = nil;
        NSDictionary<NSString*, id>* const document = listing.length > 0U ? [NSJSONSerialization JSONObjectWithData:listing options:0 error:&error] : @{};
        return required(document, error, "the listing could not be read").and_then(described);
    });
}

auto material_library::describe() -> void {
    const auto described = std::views::transform([](const auto& stage) static {
        return material_stage{
            .name = stage->name.c_str(),
            .size = stage->size,
            .parameters = stage->parameters.data(),
            .parameter_count = stage->parameters.size(),
            .presets = stage->presets.data(),
            .preset_count = stage->presets.size(),
            .members = stage->members.data(),
            .member_count = stage->members.size(),
            .role = stage->role,
            .surfaces = stage->surfaces,
            .width = stage->width,
        };
    });
    stages.assign_range(listings | described);
    parts.assign_range(components | described);
}

auto material_library::listing(std::string_view name) const -> std::optional<const Listed&> {
    const auto found = std::ranges::find(listings, name, [](const auto& stage) static -> std::string_view { return stage->name; });
    return found != listings.end() ? std::optional<const Listed&>{**found} : std::nullopt;
}

auto material_library::record(std::string_view name) const -> std::optional<const Listed&> {
    const auto found = std::ranges::find(components, name, [](const auto& part) static -> std::string_view { return part->name; });
    return found != components.end() ? std::optional<const Listed&>{**found} : listing(name);
}

auto material_library::lanes(std::uint32_t property) const -> std::uint32_t {
    const auto found = std::ranges::find(channels, property, [](const material_channel& channel) static { return static_cast<std::uint32_t>(channel.property); });
    return found != channels.end() ? found->lanes : 0U;
}
