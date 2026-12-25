#include "graphics/materials/library.hpp"

using graphics::scheduling::Cause;
using graphics::scheduling::each;
using graphics::scheduling::failure;
using graphics::scheduling::Outcome;
using graphics::scheduling::required;

namespace graphics::materials {
namespace {

// --- [TYPES] ---------------------------------------------------------------------------

using Json = NSDictionary<NSString*, id>;

struct Stored {
    std::uint32_t offset;
    std::uint32_t lanes;
    material_scalar scalar;
};

struct Reflected_type {
    MTLDataType type;
    std::uint32_t lanes;
    material_scalar scalar;
};

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array reflected_types{
    Reflected_type{MTLDataTypeFloat, 1U, material_scalar_float}, Reflected_type{MTLDataTypeFloat2, 2U, material_scalar_float}, Reflected_type{MTLDataTypeFloat3, 3U, material_scalar_float},
    Reflected_type{MTLDataTypeFloat4, 4U, material_scalar_float}, Reflected_type{MTLDataTypeUInt, 1U, material_scalar_uint}, Reflected_type{MTLDataTypeInt, 1U, material_scalar_int},
    Reflected_type{MTLDataTypeUShort, 1U, material_scalar_short}, Reflected_type{MTLDataTypeUChar, 1U, material_scalar_byte}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [JSON]

auto text(Json* of, NSString* key) -> std::string {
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

auto each_item(Json* of, NSString* key, std::invocable<Json*> auto step) -> void {
    NSArray<Json*>* const held = of[key];
    [held enumerateObjectsUsingBlock:[&](Json* item, NSUInteger, BOOL*) { step(item); }];
}

// --- [REFLECTION]

auto each_field(MTLStructType* _Nullable type, const std::string& prefix, std::size_t base, const std::function<void(const std::string&, Stored)>& step) -> void {
    [type.members enumerateObjectsUsingBlock:[&](MTLStructMember* member, NSUInteger, BOOL*) {
        MTLArrayType* const row = member.arrayType;
        const auto count = row != nil ? row.arrayLength : 1U;
        MTLStructType* const nested = row != nil ? row.elementStructType : member.structType;
        const auto kind = row != nil ? row.elementType : member.dataType;
        std::ranges::for_each(std::views::indices(count), [&](std::size_t index) {
            const auto path = prefix + std::string{scheduling::text(member.name)} + (row != nil ? '[' + std::to_string(index) + ']' : "");
            const auto offset = base + member.offset + index * (row != nil ? row.stride : 0U);
            const auto* const known = std::ranges::find(reflected_types, kind, &Reflected_type::type);
            nested != nil ? each_field(nested, path + '.', offset, step) : step(path, {static_cast<std::uint32_t>(offset), known != reflected_types.end() ? known->lanes : 0U, known != reflected_types.end() ? known->scalar : material_scalar_float});
        });
    }];
}

auto written(std::vector<std::byte>& record, Stored at, const std::array<double, 4U>& values) -> void {
    std::ranges::for_each(std::views::indices(std::size_t{at.lanes}), [&](std::size_t lane) {
        const auto value = values[lane];
        const auto word = at.scalar == material_scalar_float ? std::bit_cast<std::array<std::byte, 4U>>(static_cast<float>(value))
                          : at.scalar == material_scalar_int ? std::bit_cast<std::array<std::byte, 4U>>(static_cast<std::int32_t>(value))
                                                             : std::bit_cast<std::array<std::byte, 4U>>(static_cast<std::uint32_t>(value));
        const auto size = scalar_size(at.scalar);
        std::ranges::copy(word | std::views::take(size), std::span{record}.subspan(at.offset + lane * size, size).begin());
    });
}

// --- [LISTING]

auto listed(Json* stage, id<MTLBufferBinding> binding, std::uint32_t surfaces) -> Outcome<std::unique_ptr<Listed>> {
    auto made = std::make_unique<Listed>(Listed{.name = text(stage, @"name"), .size = binding.bufferDataSize, .surfaces = surfaces});
    std::unordered_map<std::string, Stored> fields{};
    each_field(binding.bufferStructType, "", 0U, [&](const std::string& path, Stored at) { path.ends_with("reserved") || path.contains("reserved[") ? void() : void(fields.emplace(path, at)); });
    const auto kept = [&](Json* of, NSString* key) { return made->text.emplace_back(text(of, key)).c_str(); };
    std::vector<std::string> strangers{};
    each_item(stage, @"parameters", [&](Json* parameter) {
        const auto found = fields.find(text(parameter, @"path"));
        const auto least = number(parameter[@"least"], -INFINITY);
        const auto most = number(parameter[@"most"], INFINITY);
        auto& cases = made->cases.emplace_back();
        each_item(parameter, @"cases", [&](Json* choice) { cases.push_back({.name = kept(choice, @"name"), .value = static_cast<std::uint32_t>(number(choice[@"value"]))}); });
        const auto keep = [&](Stored at) {
            made->parameters.push_back({
                .path = kept(parameter, @"path"),
                .meaning = kept(parameter, @"meaning"),
                .code = kept(parameter, @"code"),
                .unit = static_cast<parameter_unit>(number(parameter[@"unit"])),
                .scalar = at.scalar,
                .offset = at.offset,
                .lanes = at.lanes,
                .least = least,
                .most = most,
                .usual_least = number(parameter[@"usual_least"], least),
                .usual_most = number(parameter[@"usual_most"], most),
                .cases = cases.data(),
                .case_count = cases.size(),
            });
        };
        found != fields.end() && found->second.lanes > 0U ? keep(found->second) : strangers.push_back(text(parameter, @"path"));
    });
    each_item(stage, @"presets", [&](Json* preset) {
        auto& record = made->records.emplace_back(made->size);
        Json* const values = preset[@"values"];
        [values enumerateKeysAndObjectsUsingBlock:[&](NSString* path, id value, BOOL*) {
            const auto found = fields.find(std::string{scheduling::text(path)});
            found != fields.end() ? written(record, found->second, numbers<double>(value)) : strangers.emplace_back(scheduling::text(path));
        }];
        made->presets.push_back({.name = kept(preset, @"name"), .record = record.data()});
    });
    return !strangers.empty()                         ? failure(Cause::invalid, made->name + ": the listing names " + strangers.front() + ", which the shader library does not hold")
           : made->parameters.size() != fields.size() ? failure(Cause::invalid, made->name + ": the shader library holds " + std::to_string(fields.size()) + " controls and the listing " + std::to_string(made->parameters.size()))
                                                      : Outcome<std::unique_ptr<Listed>>{std::move(made)};
}

}

auto answered(const material_error* _Nullable* _Nullable error, const Outcome<>& outcome) noexcept -> material_status {
    constexpr std::array statuses{material_status_failed, material_status_invalid, material_status_missing, material_status_unsupported, material_status_out_of_memory, material_status_stalled};
    const auto status = outcome ? material_status_done : statuses[std::to_underlying(outcome.error().cause)];
    error != nullptr ? void(*error = outcome ? nullptr : new (std::nothrow) material_error{.status = status, .message = outcome.error().message}) : void();
    return status;
}

}

using graphics::materials::each_item;
using graphics::materials::Json;
using graphics::materials::Listed;
using graphics::materials::listed;
using graphics::materials::number;
using graphics::materials::numbers;
using graphics::materials::text;

// --- [LIBRARY] -------------------------------------------------------------------------

auto material_library::binding(const std::string& kernel, NSUInteger slot) const -> id<MTLBufferBinding> _Nullable {
    NSString* const name = @(kernel.c_str());
    const auto& libraries = machine->pipelines().functions();
    const auto found = std::ranges::find_if(libraries, [name](id<MTLLibrary> library) { return [library.functionNames containsObject:name]; });
    NSArray<id<MTLBinding>>* const bindings = found != libraries.end() ? [*found reflectionForFunctionWithName:name].bindings : @[];
    const auto at = [bindings indexOfObjectPassingTest:^BOOL(id<MTLBinding> held, NSUInteger, BOOL*) { return held.type == MTLBindingTypeBuffer && held.index == slot; }];
    return at != NSNotFound ? static_cast<id<MTLBufferBinding>>(bindings[at]) : nil;
}

auto material_library::open(const material_shaders& source) -> Outcome<> {
    const auto* const located = source.path;
    const std::string path{located != nullptr ? located : ""};
    NSURL* const beside = [NSURL fileURLWithPath:@((path.substr(0U, path.find_last_of('.')) + ".json").c_str())];
    NSData* const stated = [NSData dataWithBytes:source.listing length:source.listing_size];
    NSData* const listing = stated.length > 0U || path.empty() ? stated : [NSData dataWithContentsOfURL:beside];
    const auto staged = [&](Json* stage) -> Outcome<> {
        const auto name = text(stage, @"name");
        return required<id<MTLBufferBinding>>(binding(name, 0U), nil, name + " is in no opened shader library", Cause::missing).and_then([&](id<MTLBufferBinding> record) {
            return listed(stage, record, binding(name, 5U) != nil ? 2U : 1U);
        }).transform([&](std::unique_ptr<Listed> made) { listings.push_back(std::move(made)); });
    };
    const auto channelled = [&](Json* row) {
        const auto kept = [&](NSString* key) { return names.emplace_back(text(row, key)).c_str(); };
        const auto value = [&](NSString* key) { return number(row[key]); };
        channels.push_back({
            .name = kept(@"name"),
            .exchange = kept(@"exchange"),
            .meaning = kept(@"meaning"),
            .code = kept(@"code"),
            .property = static_cast<material_property>(value(@"property")),
            .unit = static_cast<parameter_unit>(value(@"unit")),
            .lanes = static_cast<std::uint32_t>(value(@"lanes")),
            .color = static_cast<std::uint32_t>(value(@"color")),
            .least = value(@"least"),
            .most = value(@"most"),
            .unformed = std::bit_cast<simd_float4>(numbers<float>(row[@"unformed"])),
        });
    };
    const auto described = [&](Json* document) {
        NSArray<Json*>* const rows = document[@"stages"];
        channels.empty() ? each_item(document, @"channels", channelled) : void();
        return each(std::views::indices(rows.count), [&](NSUInteger row) { return staged(rows[row]); });
    };
    NSError* error = nil;
    const id<MTLLibrary> opened = path.empty() ? [device() newLibraryWithData:dispatch_data_create(static_cast<const void* _Nonnull>(source.bytes), source.size, nullptr, DISPATCH_DATA_DESTRUCTOR_DEFAULT) error:&error]
                                               : [device() newLibraryWithURL:[NSURL fileURLWithPath:@(path.c_str())] error:&error];
    return required(opened, error, "the shader library could not be opened", Cause::missing).and_then([&](id<MTLLibrary> made) -> Outcome<> {
        machine->pipelines().add(made);
        NSError* unread = nil;
        Json* const document = listing.length > 0U ? [NSJSONSerialization JSONObjectWithData:listing options:0 error:&unread] : @{};
        return required(document, unread, "the listing could not be read").and_then(described);
    });
}

auto material_library::describe() -> void {
    stages.assign_range(listings | std::views::transform([](const auto& stage) static {
        return material_stage{
            .name = stage->name.c_str(),
            .size = stage->size,
            .parameters = stage->parameters.data(),
            .parameter_count = stage->parameters.size(),
            .presets = stage->presets.data(),
            .preset_count = stage->presets.size(),
            .surfaces = stage->surfaces,
        };
    }));
}

auto material_library::listing(std::string_view name) const -> const Listed* _Nullable {
    const auto found = std::ranges::find(listings, name, [](const auto& stage) static -> std::string_view { return stage->name; });
    return found != listings.end() ? found->get() : nullptr;
}

auto material_library::lanes(std::uint32_t property) const -> std::uint32_t {
    const auto found = std::ranges::find(channels, property, [](const material_channel& channel) static { return static_cast<std::uint32_t>(channel.property); });
    return found != channels.end() ? found->lanes : 0U;
}
