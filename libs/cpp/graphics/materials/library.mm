#include "library.hpp"

#include <bit>
#include <cmath>
#include <limits>
#include <unordered_set>

#include "data/outcomes/traversal.hpp"
#include "graphics/shading/fields/noise.h"

using data::outcomes::each;
using graphics::scheduling::Cause;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::required;
using graphics::scheduling::viewed;

namespace graphics::materials {
namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [JSON]

auto text(NSDictionary<NSString*, id>* of, NSString* key) -> std::string {
    NSString* const held = of[key];
    return std::string{scheduling::text(held)};
}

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

auto unique_keys(const std::ranges::sized_range auto& rows, auto key, std::string_view owner) -> std::expected<void, Failure> {
    std::unordered_set<std::string> names;
    names.reserve(std::ranges::size(rows));
    return each(rows | std::views::transform(key), [&](const char* name) -> std::expected<void, Failure> {
        const bool inserted = names.emplace(scheduling::text([@(name) precomposedStringWithCanonicalMapping])).second;
        return inserted ? std::expected<void, Failure>{} : failure(Cause::invalid, std::format("{} repeats {}", owner, name));
    });
}

template <typename Value>
auto decode_enum(NSDictionary<NSString*, NSNumber*>* known, NSString* _Nullable name) -> std::optional<Value> {
    return scheduling::filled(name).and_then([&](NSString* key) { return scheduling::filled(known[key]); }).and_then([](NSNumber* value) static -> std::optional<Value> {
        const auto raw = value.unsignedIntValue;
        return [value isEqualToNumber:@(raw)] ? std::optional{static_cast<Value>(raw)} : std::nullopt;
    });
}

auto decode_definition(NSDictionary<NSString*, id>* stage, material_role role, NSDictionary<NSString*, NSNumber*>* scalars) -> std::expected<std::unique_ptr<Record_definition>, Failure> {
    static constexpr std::array types{
#define MATERIAL_TYPE(name, type) std::pair{std::string_view{#name}, material_scalar_##name},
        MATERIAL_SCALARS(MATERIAL_TYPE)
#undef MATERIAL_TYPE
    };
    const auto whole = [](NSDictionary<NSString*, id>* of, NSString* key) static { return static_cast<NSNumber*>(of[key]).unsignedIntValue; };
    auto made = std::make_unique<Record_definition>(Record_definition{
        .definition = stage,
        .name = text(stage, @"name"),
        .size = whole(stage, @"size"),
        .surfaces = whole(stage, @"surfaces"),
        .role = role,
        .width = static_cast<NSNumber*>(stage[@"width"]).floatValue
    });

    const auto kept = [&](NSDictionary<NSString*, id>* of, NSString* key) -> const std::string& { return made->text.emplace_back(text(of, key)); };
    NSArray<NSDictionary<NSString*, id>*>* const controls = stage[@"parameters"];
    const auto registered = each(std::views::indices(controls.count), [&](std::size_t index) -> std::expected<void, Failure> {
        auto* const parameter = controls[index];
        const auto path = text(parameter, @"path");
        NSString* const type = parameter[@"scalar"];
        const auto scalar = decode_enum<material_scalar>(scalars, type);
        const auto offset = whole(parameter, @"offset");
        const auto lanes = whole(parameter, @"lanes");
        const auto add = [&] -> std::expected<void, Failure> {
            const auto bound = [&](NSString* key, double absent) {
                NSNumber* const value = parameter[key];
                return value == nil ? absent : *scalar == material_scalar_float32 ? double{value.floatValue} : value.doubleValue;
            };
            const auto least = bound(@"least", -std::numeric_limits<double>::infinity());
            const auto most = bound(@"most", std::numeric_limits<double>::infinity());
            std::vector<material_case> cases;
            each_item(parameter, @"cases", [&](NSDictionary<NSString*, id>* choice) {
                cases.push_back({.name = kept(choice, @"name").c_str(), .value = static_cast<NSNumber*>(choice[@"value"]).longLongValue});
            });
            const auto count = cases.size();
            made->parameters.push_back({
                .path = kept(parameter, @"path").c_str(),
                .meaning = kept(parameter, @"meaning").c_str(),
                .code = kept(parameter, @"code").c_str(),
                .unit = static_cast<parameter_unit>(whole(parameter, @"unit")),
                .scalar = *scalar,
                .offset = offset,
                .lanes = lanes,
                .least = least,
                .most = most,
                .usual_least = bound(@"usual_least", least),
                .usual_most = bound(@"usual_most", most),
                .cases = cases.empty() ? nullptr : made->cases.emplace_back(std::move(cases)).data(),
                .case_count = count,
                .color = static_cast<NSNumber*>(parameter[@"color"]).boolValue ? 1U : 0U,
            });
            return {};
        };
        return !scalar || !std::ranges::contains(types, std::pair{scheduling::text(type), *scalar})
                   ? failure(Cause::unsupported, std::format("{}.{} uses the unknown scalar {}", made->name, path, scheduling::text(type)))
               : lanes == 0U || lanes > 4U || offset % material_scalar_size(*scalar) != 0U || offset + std::size_t{lanes} * material_scalar_size(*scalar) > made->size
                   ? failure(Cause::invalid, std::format("{}.{} lies outside its listed record", made->name, path))
                   : add();
    });
    const auto records = [&] {
        each_item(stage, @"parts", [&](NSDictionary<NSString*, id>* member) {
            made->members.push_back({.path = kept(member, @"path").c_str(), .part = kept(member, @"part").c_str(), .offset = whole(member, @"offset")});
        });
        NSArray<NSDictionary<NSString*, id>*>* const presets = stage[@"presets"];
        return each(std::views::indices(presets.count), [&](std::size_t index) {
            auto* const preset = presets[index];
            auto& record = made->records.emplace_back(made->size);
            auto& entries = made->entries.emplace_back();
            NSDictionary<NSString*, NSArray<NSNumber*>*>* const values = preset[@"values"];
            NSDictionary<NSString*, NSString*>* const names = preset[@"names"];
            NSArray<NSString*>* const paths = values.allKeys;
            const auto write = [&](std::size_t item) -> std::expected<void, Failure> {
                NSString* const path = paths[item];
                const auto at = std::ranges::find(made->parameters, scheduling::text(path), [](const material_parameter& control) static { return std::string_view{control.path}; });
                NSArray<NSNumber*>* const lanes = values[path];
                const auto invalid = [&] { return failure(Cause::invalid, std::format("{}.{} cannot set {}", made->name, text(preset, @"name"), scheduling::text(path))); };
                const auto put = [&](std::size_t lane) -> std::expected<void, Failure> {
                    const auto value = lanes[lane].doubleValue;
                    const auto [least, most] = limits_of(at->scalar);
                    const bool fits = value >= least && value <= most && (at->scalar == material_scalar_float32 || std::is_eq(std::trunc(value) <=> value));
                    const auto assign = [&] -> std::expected<void, Failure> {
                        store(std::span{record}.subspan(at->offset + lane * material_scalar_size(at->scalar)), at->scalar, value);
                        return {};
                    };
                    return fits ? assign() : invalid();
                };
                return at == made->parameters.end() || at->lanes != lanes.count ? invalid() : each(std::views::indices(lanes.count), put);
            };
            return each(std::views::indices(paths.count), write).transform([&] {
                [names enumerateKeysAndObjectsUsingBlock:[&](NSString* place, NSString* name, BOOL*) {
                    entries.push_back({.place = made->text.emplace_back(scheduling::text(place)).c_str(), .name = made->text.emplace_back(scheduling::text(name)).c_str()});
                }];
                made->presets.push_back(
                    {.name = kept(preset, @"name").c_str(),
                        .record = record.data(),
                        .entries = entries.data(),
                        .entry_count = entries.size(),
                        .source = preset[@"source"] != nil ? kept(preset, @"source").c_str() : nullptr});
            });
        });
    };
    return registered.and_then([&] { return unique_keys(made->parameters, &material_parameter::path, made->name); })
        .and_then([&] { return each(made->cases, [&](const auto& cases) { return unique_keys(cases, &material_case::name, made->name); }); })
        .and_then(records)
        .and_then([&] { return unique_keys(made->members, &material_member::path, made->name); })
        .and_then([&] { return unique_keys(made->presets, &material_preset::name, made->name); })
        .and_then([&] { return each(made->entries, [&](const auto& entries) { return unique_keys(entries, &material_entry::place, made->name); }); })
        .transform([&] { return std::move(made); });
}

}

// --- [RECORDS]

auto Record_definition::preset(std::string_view wanted) const -> std::optional<const material_preset&> {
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
    return with_scalar(parameter.scalar, [&]<typename Number> {
        std::array<std::byte, sizeof(Number)> word{};
        std::ranges::copy(record.subspan(parameter.offset + lane * sizeof(Number), sizeof(Number)), word.begin());
        return static_cast<double>(std::bit_cast<Number>(word));
    });
}

auto store(std::span<std::byte> record, material_scalar scalar, double value) -> void {
    with_scalar(scalar, [&]<typename Number> { std::ranges::copy(std::bit_cast<std::array<std::byte, sizeof(Number)>>(static_cast<Number>(value)), record.begin()); });
}

auto broken(const Record_definition& stage, std::span<const std::byte> record, std::span<const material_varying> varying) -> std::optional<const material_parameter&> {
    const auto absent = [&](const material_parameter& parameter) {
        const std::string_view path{parameter.path};
        const auto part = path.substr(0U, path.ends_with(']') ? path.size() : path.rfind('.') + 1U);
        const auto empty = [&](const material_parameter& other) {
            const auto drives = [&](const material_varying& control) { return control.offset < end_of(other) && other.offset < end_of(control); };
            return !std::string_view{other.path}.starts_with(part)
                   || (std::ranges::none_of(varying, drives)
                       && std::ranges::all_of(record.subspan(other.offset, std::size_t{other.lanes} * material_scalar_size(other.scalar)), [](std::byte held) static { return held == std::byte{}; }));
        };
        return !part.empty() && std::ranges::all_of(stage.parameters, empty);
    };
    const auto outside = [&](const material_parameter& parameter) {
        const auto [least, most] = limits_of(parameter.scalar);
        const auto limited = [&](double value) { return value >= least && value <= most && value >= parameter.least && value <= parameter.most; };
        const auto known = [&](double value) {
            return parameter.case_count == 0U
                   || std::ranges::any_of(viewed(parameter.cases, parameter.case_count), [value](const material_case& held) { return std::is_eq(static_cast<double>(held.value) <=> value); });
        };
        const auto fixed = std::ranges::all_of(std::views::indices(std::size_t{parameter.lanes}), [&](std::size_t lane) {
            const auto value = loaded(record, parameter, lane);
            return limited(value) && known(value);
        });
        const auto driven = std::ranges::all_of(varying, [&](const material_varying& control) {
            return std::ranges::all_of(std::views::indices(std::size_t{control.lanes}), [&](std::size_t lane) {
                const auto size = material_scalar_size(control.scalar);
                const auto offset = control.offset + lane * size;
                const bool apart = offset + size <= parameter.offset || offset >= end_of(parameter);
                return apart || (control.scalar == parameter.scalar && limited(double{control.least[lane]}) && limited(double{control.most[lane]}));
            });
        });
        return !(fixed || absent(parameter)) || !driven;
    };
    const auto found = std::ranges::find_if(stage.parameters, outside);
    return found != stage.parameters.end() ? std::optional<const material_parameter&>{*found} : std::nullopt;
}

// --- [TEXTURES]

auto pixel_type(MTLPixelFormat format) -> MTLDataType {
    constexpr std::array counts{
        MTLPixelFormatR8Uint,
        MTLPixelFormatRG8Uint,
        MTLPixelFormatRGBA8Uint,
        MTLPixelFormatR16Uint,
        MTLPixelFormatRG16Uint,
        MTLPixelFormatRGBA16Uint,
        MTLPixelFormatR32Uint,
        MTLPixelFormatRG32Uint,
        MTLPixelFormatRGBA32Uint,
        MTLPixelFormatRGB10A2Uint
    };
    constexpr std::array integers{
        MTLPixelFormatR8Sint,
        MTLPixelFormatRG8Sint,
        MTLPixelFormatRGBA8Sint,
        MTLPixelFormatR16Sint,
        MTLPixelFormatRG16Sint,
        MTLPixelFormatRGBA16Sint,
        MTLPixelFormatR32Sint,
        MTLPixelFormatRG32Sint,
        MTLPixelFormatRGBA32Sint
    };
    constexpr std::array other{MTLPixelFormatInvalid, MTLPixelFormatDepth16Unorm, MTLPixelFormatDepth32Float, MTLPixelFormatStencil8, MTLPixelFormatDepth32Float_Stencil8, MTLPixelFormatX32_Stencil8};
    return std::ranges::contains(counts, format)     ? MTLDataTypeUInt
           : std::ranges::contains(integers, format) ? MTLDataTypeInt
           : std::ranges::contains(other, format)    ? MTLDataTypeNone
                                                     : MTLDataTypeFloat;
}

auto Library::accepts(id<MTLTexture> _Nullable texture, MTLTextureUsage usage, MTLDataType value, MTLTextureType type) const -> bool {
    return texture != nil && texture.device == device() && texture.textureType == type && !texture.framebufferOnly && texture.storageMode != MTLStorageModeMemoryless
           && pixel_type(texture.pixelFormat) == value && value != MTLDataTypeNone && (texture.usage == MTLTextureUsageUnknown || (texture.usage & usage) == usage);
}

auto Library::rows(id<MTLTexture> _Nullable texture, std::uint32_t mask, MTLTextureUsage usage) const -> bool {
    return texture == nil
               ? mask == 0U
               : mask != 0U && std::bit_width(mask) <= material_texel_rows && accepts(texture, usage, MTLDataTypeFloat, MTLTextureType2DArray)
                     && (texture.pixelFormat == MTLPixelFormatRGBA32Float || texture.pixelFormat == MTLPixelFormatRGBA16Float) && texture.arrayLength >= static_cast<std::size_t>(std::popcount(mask));
}

// --- [LIBRARY]

auto Library::stride(const std::string& kernel, NSUInteger slot) const -> std::size_t {
    NSString* const name = @(kernel.c_str());
    NSArray<id<MTLBinding>>* const none = @[];
    const id<MTLLibrary> holder = machine->pipelines().library(kernel);
    NSArray<id<MTLBinding>>* const bindings = holder != nil ? [holder reflectionForFunctionWithName:name].bindings : none;
    const auto at = [bindings indexOfObjectPassingTest:^BOOL(id<MTLBinding> held, NSUInteger, BOOL*) {
        return held.type == MTLBindingTypeBuffer && held.index == slot;
    }];
    return at != NSNotFound && at < bindings.count ? static_cast<id<MTLBufferBinding>>(bindings[at]).bufferDataSize : 0U;
}

auto Library::open(const material_shaders& source) -> std::expected<void, Failure> {
    const auto* const located = source.path;
    const std::filesystem::path path{located != nullptr ? located : ""};
    NSData* const stated = source.listing != nullptr ? [NSData dataWithBytes:source.listing length:source.listing_size] : nil;
    NSData* const listing = stated.length > 0U || path.empty() ? stated : [NSData dataWithContentsOfURL:graphics::materials::file_at(std::filesystem::path{path}.replace_extension(".json").string())];
    auto& pipelines = machine->pipelines();
    const auto channelled = [&](NSDictionary<NSString*, id>* row) {
        const auto kept = [&](NSString* key) -> const std::string& { return names.emplace_back(text(row, key)); };
        const auto value = [&](NSString* key) -> NSNumber* { return row[key]; };
        channels.push_back({
            .name = kept(@"name").c_str(),
            .exchange = kept(@"exchange").c_str(),
            .meaning = kept(@"meaning").c_str(),
            .code = kept(@"code").c_str(),
            .property = static_cast<material_property>(value(@"property").unsignedIntValue),
            .unit = static_cast<parameter_unit>(value(@"unit").unsignedIntValue),
            .lanes = value(@"lanes").unsignedIntValue,
            .color = value(@"color").unsignedIntValue,
            .least = value(@"least").floatValue,
            .most = value(@"most").floatValue,
            .unformed = std::bit_cast<simd_float4>(numbers<float>(row[@"unformed"])),
        });
    };
    const auto described = [&](id<MTLLibrary> holder, NSDictionary<NSString*, id>* document) {
        NSArray<NSDictionary<NSString*, id>*>* const rows = document[@"stages"];
        NSArray<NSDictionary<NSString*, id>*>* const members = document[@"parts"];
        NSDictionary<NSString*, NSDictionary<NSString*, NSNumber*>*>* const cases = document[@"interface"][@"cases"];
        NSDictionary<NSString*, NSNumber*>* const named = cases[@"material_field_kind"];
        NSArray<NSDictionary<NSString*, id>*>* const stated_channels = document[@"channels"];
        NSString* const layout = [NSString stringWithFormat:@"layout_%@", document[@"digest"]];
        const auto register_channels = [&] -> std::expected<void, Failure> {
            const auto keep = [&] -> std::expected<void, Failure> {
                channel_definition = stated_channels;
                each_item(document, @"channels", channelled);
                return unique_keys(channels, &material_channel::name, "the material channel listing");
            };
            return stated_channels.count == 0U                           ? std::expected<void, Failure>{}
                   : channel_definition == nil                           ? keep()
                   : [channel_definition isEqualToArray:stated_channels] ? std::expected<void, Failure>{}
                                                                         : failure(Cause::unsupported, "shader libraries describe different material channels");
        };
        const auto remember = [&](NSDictionary<NSString*, id>* definition, auto& catalog, bool stage) -> std::expected<void, Failure> {
            NSString* const symbol = definition[@"name"];
            const auto name = std::string{graphics::scheduling::text(symbol)};
            const auto held = record(name);
            const auto role = stage ? graphics::materials::decode_enum<material_role>(cases[@"material_role"], definition[@"role"]) : std::optional{material_role_part};
            const auto first = stage ? pipelines.library(name) : nil;
            const auto keep = [&] {
                return decode_definition(definition, *role, cases[@"material_scalar"]).transform([&](std::unique_ptr<Record_definition> made) {
                    records.emplace(made->name, made.get());
                    catalog.push_back(std::move(made));
                });
            };
            const auto surfaces = static_cast<NSNumber*>(definition[@"surfaces"]).unsignedIntValue;
            const bool arity = stage ? surfaces == 1U || surfaces == 2U : surfaces == 0U;
            return name.empty()                                             ? failure(Cause::invalid, "a material definition needs a name")
                   : !role                                                  ? failure(Cause::unsupported, name + ": the listing uses an unknown material role")
                   : !arity                                                 ? failure(Cause::invalid, name + " declares the wrong number of input surfaces")
                   : stage && ![holder.functionNames containsObject:symbol] ? failure(Cause::missing, name + " is absent from its shader library")
                   : held                                                   ? [held->definition isEqualToDictionary:definition] && (!stage || [first.functionNames containsObject:layout])
                                                                                  ? std::expected<void, Failure>{}
                                                                                  : failure(Cause::invalid, name + " has conflicting material definitions")
                   : first != nil                                           ? failure(Cause::invalid, name + " already denotes a function in another shader library")
                                                                            : keep();
        };
        const auto named_fields = [&] {
            NSArray<NSString*>* const keys = named.allKeys;
            return each(std::views::indices(keys.count), [&](std::size_t index) -> std::expected<void, Failure> {
                NSString* const key = keys[index];
                const auto value = static_cast<material_field_kind>(named[key].unsignedIntValue);
                const auto [known, inserted] = kinds.emplace(graphics::scheduling::text(key), value);
                return inserted || known->second == value ? std::expected<void, Failure>{} : failure(Cause::invalid, known->first + " denotes conflicting field kinds");
            });
        };
        return rows.count > 0U && ![holder.functionNames containsObject:layout]
                   ? failure(Cause::unsupported, text(rows.firstObject, @"name") + ": the listing and shader library use different layouts")
                   : register_channels()
                         .and_then(named_fields)
                         .and_then([&] { return each(std::views::indices(members.count), [&](std::size_t part) { return remember(members[part], components, false); }); })
                         .and_then([&] { return each(std::views::indices(rows.count), [&](std::size_t row) { return remember(rows[row], listings, true); }); });
    };
    NSError* shader_error = nil;
    const auto data = viewed(static_cast<const std::byte*>(source.bytes), source.size);
    const auto shaders = !path.empty()   ? [device() newLibraryWithURL:graphics::materials::file_at(path.string()) error:&shader_error]
                         : !data.empty() ? [device() newLibraryWithData:dispatch_data_create(data.data(), data.size(), nullptr, DISPATCH_DATA_DESTRUCTOR_DEFAULT) error:&shader_error]
                                         : nil;
    return required<id<MTLLibrary>>(shaders, shader_error, path.empty() ? "a shader library held in memory" : path.string(), Cause::missing).and_then([&](id<MTLLibrary> holder) {
        NSError* listing_error = nil;
        NSObject* const object = listing.length > 0U ? [NSJSONSerialization JSONObjectWithData:listing options:0 error:&listing_error] : @{};
        auto* const document = [object isKindOfClass:NSDictionary.class] ? static_cast<NSDictionary<NSString*, id>*>(object) : nil;
        return required(document, listing_error, "the material listing is not a JSON object", Cause::invalid)
            .and_then([&](NSDictionary<NSString*, id>* held) { return described(holder, held); })
            .and_then([&] { return pipelines.add(holder); });
    });
}

auto Library::describe() -> std::expected<void, Failure> {
    std::map<std::string_view, bool> resolved{};
    const auto resolve = [&](this const auto& self, const Record_definition& stage) -> std::expected<void, Failure> {
        const auto [found, inserted] = resolved.emplace(stage.name, false);
        const auto member = [&](const material_member& held) -> std::expected<void, Failure> {
            const auto part = record(held.part);
            return !part || held.offset > stage.size || part->size > stage.size - held.offset
                       ? failure(Cause::invalid, std::format("{}.{} has no matching {} record", stage.name, held.path, held.part))
                       : self(*part);
        };
        return inserted        ? each(stage.members, member).transform([&] { found->second = true; })
               : found->second ? std::expected<void, Failure>{}
                               : failure(Cause::invalid, stage.name + " contains itself");
    };
    const auto described = std::views::transform([](const auto& stage) static {
        stage->definition = nil;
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
    const auto definitions = records | std::views::values;
    const auto named = unique_keys(definitions, [](const Record_definition* stage) static { return stage->name.c_str(); }, "the material listing");
    return named.and_then([&] { return each(definitions, [&](const Record_definition* stage) { return resolve(*stage); }); }).transform([&] {
        stages.assign_range(listings | described);
        parts.assign_range(components | described);
        channel_definition = nil;
        state_size = stride("material_placed", 4U);
        share_size = stride("material_varied", 6U);
    });
}

auto Library::listing(std::string_view name) const -> std::optional<const Record_definition&> {
    const auto held = record(name);
    return held && held->surfaces != 0U ? held : std::nullopt;
}

auto Library::record(std::string_view name) const -> std::optional<const Record_definition&> {
    const auto found = records.find(name);
    return found != records.end() ? std::optional<const Record_definition&>{*found->second} : std::nullopt;
}

auto Library::lanes(std::uint32_t property) const -> std::uint32_t {
    const auto found = std::ranges::find(channels, property, [](const material_channel& channel) static { return static_cast<std::uint32_t>(channel.property); });
    return found != channels.end() ? found->lanes : 0U;
}

auto Library::controls(const Record_definition& stage, std::span<const material_varying> varying) const -> std::expected<void, Failure> {
    const auto usable = [&](const material_field& field) {
        switch (field.kind) {
        case material_field_kind_image:
            return field.lane <= material_field_lane_luminance && (field.space == material_field_space_raster || field.space == material_field_space_automatic || field.scale > 0.0F);
        case material_field_kind_noise:
            return field.scale > 0.0F && field.octaves > 0U && field.octaves <= metal_octaves_limit_count && field.space != material_field_space_raster;
        case material_field_kind_property:
            return field.lane < lanes(field.property);
        case material_field_kind_identity:
            return field.property == material_property_element || field.property == material_property_constituent || field.property == material_property_part
                   || field.property == material_property_region;
        case material_field_kind_cavity:
        case material_field_kind_curvature:
            return field.radius > 0.0F && field.lane < sizeof(packed_float4) / sizeof(float);
        }
        return false;
    };
    const auto stated = [&](std::size_t index) -> std::expected<void, Failure> {
        const auto& control = varying[index];
        const auto& field = control.field;
        const auto accepts = [&](const material_parameter& parameter) {
            return parameter.scalar == control.scalar && parameter.case_count == 0U && parameter.offset <= control.offset && end_of(control) <= end_of(parameter);
        };
        const auto intersects = [&](const material_varying& other) { return other.offset < end_of(control) && control.offset < end_of(other); };
        const auto knots = std::span{field.curve.knots};
        const auto curve = [&] {
            const auto points = knots.first(field.curve.count);
            return std::ranges::is_sorted(points, {}, &material_knot::share)
                   && std::ranges::all_of(points, [](const material_knot& knot) static { return knot.share >= 0.0F && knot.share <= 1.0F && knot.taken >= 0.0F && knot.taken <= 1.0F; });
        };
        const std::array values{field.scale, field.radius, field.least, field.most, field.offset.x, field.offset.y, field.offset.z};
        const auto invalid = [&](std::string_view reason) { return failure(Cause::invalid, std::format("{}.varying[{}] {}", stage.name, index, reason)); };
        return control.lanes == 0U || std::ranges::none_of(stage.parameters, accepts) || control.offset % material_scalar_size(control.scalar) != 0U
                   ? invalid("does not address lanes of one numeric parameter")
               : std::ranges::any_of(varying.first(index), intersects) ? invalid("overlaps another varying control")
               : field.curve.count > knots.size() || !curve()          ? invalid("has a curve outside its domain")
               : field.space > material_field_space_raster || !usable(field) || !std::ranges::all_of(values, [](float value) static { return std::isfinite(value); })
                   ? invalid("has an incomplete field")
                   : std::expected<void, Failure>{};
    };
    return varying.size() > material_most_controls ? failure(Cause::invalid, stage.name + " varies more controls than one stage can") : each(std::views::indices(varying.size()), stated);
}

}
