#include "library.hxx"

#import <Metal/MTLBuffer.h>
#import <Metal/MTLTexture.h>
#import <Metal/MTLTypes.h>
#include <glaze/core/meta.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <functional>
#include <map>
#include <memory>
#include <new>
#include <numeric>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <variant>
#include <vector>

#include "composition.h"
#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/traversal.hxx"
#include "following.hxx"
#include "graphics/materials/interface_digest.h"
#include "graphics/materials/weathering/exposure.h"
#include "graphics/scheduling/queue.h"
#include "graphics/scheduling/queue.hxx"
#include "graphics/scheduling/transients.hxx"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/field.h"
#include "interface.h"

using data::outcomes::each;
using graphics::scheduling::Cause;
using graphics::scheduling::contain;
using graphics::scheduling::Failure;
using graphics::scheduling::failure;
using graphics::scheduling::Opening;
using graphics::scheduling::Pass;
using graphics::scheduling::Range;
using graphics::scheduling::Schedule;

namespace graphics::materials {

namespace {

auto parts_in(const Library& library, const Node& node) -> std::vector<Part> {
    return library.catalog->record(node.stage).transform([&](const Definition& stage) { return parts_of(stage, node.made, {}, node.place); }).value_or(std::vector<Part>{});
}

}

// --- [LIBRARIES]

auto catalog_of(const material_library& library) -> std::shared_ptr<const Catalog> { return library.catalog; }

auto host_of(const material_library& library) -> std::shared_ptr<const void> { return library.state; }

auto on_device(const material_library& library) -> std::expected<std::reference_wrapper<const Library>, Failure> {
    return library.state != nullptr ? std::expected<std::reference_wrapper<const Library>, Failure>{*library.state} : failure(Cause::unsupported, "the library was opened without a device");
}

auto Library::loss_of(std::string_view stage) const -> material_loss {
    const auto found = losses.find(stage);
    return found != losses.end() ? found->second : material_loss_none;
}

auto Library::found_losses() const -> std::map<std::string, material_loss, std::less<>> {
    const auto kind = [this](const Definition& stage) {
        const auto offers = [&](material_loss loss) { return queue->library(lost_kernel(stage.name, loss)) != nil; };
        return offers(material_loss_broken) ? material_loss_broken : offers(material_loss_worn) ? material_loss_worn : material_loss_none;
    };
    return catalog->records | std::views::transform([&](const Definition& stage) { return std::pair{stage.name, kind(stage)}; }) | std::views::filter([](const auto& found) static {
        return found.second != material_loss_none;
    }) | std::ranges::to<std::map<std::string, material_loss, std::less<>>>();
}

// --- [PROGRAMS]

auto library_of(const material_program& program) -> const Library& { return *program.state->library; }

auto compile_program(const Library& library, Built made, id<NSObject> _Nullable backing) -> std::expected<std::unique_ptr<material_program, std::constant_wrapper<material_program_destroy>>, Failure> {
    const auto measured = [](std::shared_ptr<const Program> program) static {
        const auto& graph = program->surfaces.graph;
        const auto fields = field_nodes(data::outcomes::borrowed(graph.fields, graph.field_count));
        const auto uneven = [&](const field_control& control) { return control.offset != offsetof(material_weathering, burnish) && varies(fields, control); };
        const auto even = [&](const Node& node) -> std::expected<void, Failure> {
            return node.stage == glz::name_v<material_weathering> && std::ranges::any_of(node.made.controls, uneven)
                       ? failure(Cause::unsupported, node.place + " follows a field that varies over the surface, and one storm meets all of it. Only burnish can. Shelter a part of it by its rain")
                       : std::expected<void, Failure>{};
        };
        return each(program->surfaces.nodes, even).transform([&] {
            return std::unique_ptr<material_program, std::constant_wrapper<material_program_destroy>>{new material_program{std::move(program)}};
        });
    };
    const auto compiled = [&](std::vector<float> spans) {
        return prepare(library, made.nodes, spans).and_then([&] { return measured(std::make_shared<const Program>(library, std::move(made), std::move(spans), backing)); });
    };
    return each(std::views::concat(made.nodes, made.fields), std::bind_front(shows, std::cref(library)))
        .and_then([&] { return each(made.nodes, std::bind_front(states, std::cref(library))); })
        .and_then([&] { return spans_of(library, made.nodes); })
        .and_then(compiled);
}

auto asked(const Library& library, std::span<const Question> questions, std::size_t size) -> std::expected<id<MTLBuffer> _Nullable, Failure> {
    const auto& queue = *library.queue;
    const auto told = [&](id<MTLBuffer> answers) {
        std::vector<Pass> passes{};
        passes.reserve(questions.size());
        const auto same = [](const Question& first, const Question& next) static { return &first.record.get() == &next.record.get(); };
        const auto ask = [&](const auto& group) {
            return uploaded(queue.memory(), group.front().record.get()).transform([&](const Uploaded& held) {
                std::ranges::for_each(group, [&](const Question& own) {
                    passes.push_back({
                        .kernel = {.name = own.kernel},
                        .grid = MTLSizeMake(1U, 1U, 1U),
                        .arguments =
                            {{.slot = 0U, .value = Range{.buffer = held.buffer, .offset = held.offset(own.at)}}, {.slot = 1U, .value = Range{.buffer = answers, .offset = passes.size() * size}}},
                        .written = {answers},
                    });
                });
            });
        };
        return each(questions | std::views::chunk_by(same), ask)
            .and_then([&] { return queue.submit([&](Schedule& schedule) { return schedule.run(std::span<const Pass>{passes}); }); })
            .transform([&]->id<MTLBuffer> _Nullable { return answers; });
    };
    return questions.empty() ? std::expected<id<MTLBuffer> _Nullable, Failure>{nil} : scheduling::buffer(queue.memory(), questions.size() * size, MTLResourceStorageModeShared).and_then(told);
}

auto spans_of(const Library& library, std::span<const Node> nodes) -> std::expected<std::vector<float>, Failure> {
    std::vector<std::size_t> owners{};
    std::vector<Question> questions{};
    std::ranges::for_each(std::views::enumerate(nodes), [&](const auto& entry) {
        const auto& [index, node] = entry;
        const auto parts = parts_in(library, node);
        const auto before = questions.size();
        questions.append_range(parts | std::views::transform([&](const Part& part) -> std::optional<Question> {
            auto kernel = part.definition->name + "_span";
            return library.queue->library(kernel) != nil ? std::optional<Question>{std::in_place, std::move(kernel), std::cref(node.made), part.at} : std::nullopt;
        }) | std::views::join);
        owners.insert(owners.end(), questions.size() - before, static_cast<std::size_t>(index));
    });
    return asked(library, questions, sizeof(float)).transform([&](id<MTLBuffer> _Nullable widths) {
        std::vector<float> spans(nodes.size());
        std::ranges::for_each(std::views::zip(owners, data::outcomes::borrowed(static_cast<const float*>(widths.contents), owners.size())), [&](const auto& row) {
            const auto& [node, width] = row;
            spans[node] = std::max(spans[node], width);
        });
        return spans;
    });
}

auto remembers(const Library& library, std::span<const Node> nodes, std::span<const float> spans) -> bool {
    return std::ranges::any_of(nodes, [&](const Node& node) { return library.loss_of(node.stage) != material_loss_none; }) || std::ranges::any_of(spans, [](float span) static { return span > 0.0F; });
}

auto prepare(const Library& library, std::span<const Node> nodes, std::span<const float> spans) -> std::expected<void, Failure> {
    const auto loses = [&](const Node& node) { return library.loss_of(node.stage) != material_loss_none; };
    const bool losing = remembers(library, nodes, spans);
    const auto varied = [](const Node& node) static { return !node.made.controls.empty(); };
    const auto kernel = [&](std::string name, const Node& node) { return stage_kernel(std::move(name), varied(node), losing, stage_parts(library, node)); };
    auto made = nodes | std::views::transform([&](const Node& node) { return kernel(node.stage, node); }) | std::ranges::to<std::vector>();
    made.append_range(nodes | std::views::filter(loses) | std::views::transform([&](const Node& node) { return kernel(lost_kernel(node.stage, library.loss_of(node.stage)), node); }));
    return library.queue->prepare(made);
}

auto stage_parts(const Library& library, const Node& node) -> Stage_parts {
    const auto definition = library.catalog->record(node.stage);
    const auto rests = [&](const Span_in_record& part) {
        const auto inside = [&](std::size_t offset) { return offset >= part.offset && offset < part.offset + part.size; };
        const auto named = [&](std::size_t offset) {
            return std::ranges::any_of(
                node.made.pictures, [&](const Picture_slot& slot) { return slot.at.list == 0U && offset - (slot.at.offset + offsetof(field_picture_slot, path)) < sizeof(void*); });
        };
        const auto supplied = [&](const auto& member) {
            const auto& [parameter, type] = member;
            const auto filled = [](const material_parameter& held) static { return (held.flags & material_parameter_flags_supplied) != 0U; };
            return parameter.offset == part.offset && type != nullptr && holds(*type, filled);
        };
        return std::ranges::all_of(std::views::iota(part.offset, part.offset + part.size), [&](std::size_t offset) { return node.made.record[offset] == std::byte{} || named(offset); })
               && std::ranges::none_of(node.made.controls, [&](const field_control& control) { return control.rows == 0U && inside(control.offset); })
               && std::ranges::none_of(std::views::zip(definition->parameters, definition->parts), supplied);
    };
    const auto parts = definition ? std::span{definition->omitted} : std::span<const Span_in_record>{};
    const auto absent = std::ranges::fold_left(std::views::indices(parts.size()), 0U, [&](std::uint32_t held, std::size_t part) { return held | std::uint32_t{rests(parts[part])} << part; });
    const auto join = definition.and_then([&](const Definition& stage) -> std::optional<scheduling::Constant> {
        const auto contribution = [](const Definition* _Nullable type) static { return type != nullptr && type->name == glz::name_v<material_contribution>; };
        const auto found = std::ranges::find_if(stage.parts, contribution);
        const auto mode = [&] {
            const auto offset = stage.parameters[static_cast<std::size_t>(found - stage.parts.begin())].offset;
            const auto rows = got<material_contribution_rows>(node.made.at({.offset = offset}));
            const bool detail = std::ranges::any_of(data::outcomes::borrowed(rows.first, rows.count), [](const material_contribution& row) static { return row.detail > 0.0F; });
            return scheduling::Constant{.index = material_join_constant, .value = rows.count == 0U ? material_join_whole : detail ? material_join_detailed : material_join_selected};
        };
        return found != stage.parts.end() ? std::optional{mode()} : std::nullopt;
    });
    return {.absent = absent, .join = join};
}

// --- [TEXTURES]

auto pictured(std::vector<Node> nodes, std::vector<id<MTLTexture>>& images) -> std::vector<Node> {
    const auto form_of = [](MTLTextureType type) static {
        return type == MTLTextureType3D ? field_picture_form_volume : type == MTLTextureType2DArray ? field_picture_form_layers : field_picture_form_single;
    };
    std::ranges::for_each(nodes, [&](Node& node) {
        std::ranges::for_each(node.made.pictures, [&](const Picture_slot& held) {
            auto slot = got<field_picture_slot>(node.made.at(held.at));
            const auto texture = images.emplace_back(texture_of(slot));
#ifdef __OBJC__
            slot.texture = (__bridge void*)texture;
#else
            slot.texture = static_cast<void*>(texture);
#endif
            slot.form = texture != nil ? form_of(texture.textureType) : field_picture_form_single;
            put(node.made.at(held.at), slot);
        });
    });
    return nodes;
}

auto shows(const Library& library, const Node& node) -> std::expected<void, Failure> {
    const auto readable = [&](const Picture_slot& slot) {
        const auto texture = texture_of(got<field_picture_slot>(node.made.at(slot.at)));
        return std::ranges::any_of(
            std::array{MTLTextureType2D, MTLTextureType2DArray, MTLTextureType3D}, [&](MTLTextureType type) { return library.accepts(texture, MTLTextureUsageShaderRead, MTLDataTypeFloat, type); });
    };
    const auto unread = std::ranges::find_if_not(node.made.pictures, readable);
    return unread == node.made.pictures.end() ? std::expected<void, Failure>{}
                                              : failure(Cause::invalid, unread->place + " needs a readable texture of numbers on the device of the library: a picture, an array of them or a volume");
}

auto states(const Library& library, const Node& node) -> std::expected<void, Failure> {
    return each(parts_in(library, node), [&](const Part& own) -> std::expected<void, Failure> {
        const auto& name = own.definition->name;
        const auto property = name == glz::name_v<material_adjustment>     ? got<material_adjustment>(node.made.at(own.at)).property
                              : name == glz::name_v<material_contribution> ? got<material_contribution>(node.made.at(own.at)).property
                                                                           : material_property_height;
        return material_property_is_stated(property)
                   ? std::expected<void, Failure>{}
                   : failure(Cause::invalid, std::format("{} states {}, which a surface works out of its other properties", node.place, library.catalog->name(property)));
    });
}

auto uploaded(const scheduling::Memory& memory, const Record_bytes& record) -> std::expected<Uploaded, Failure> {
    const auto aligned = [](const std::vector<std::byte>& block) static { return (block.size() + field_alignment - 1UZ) / field_alignment * field_alignment; };
    std::vector<std::size_t> starts(record.lists.size());
    const auto header = aligned(record.record);
    std::transform_exclusive_scan(record.lists.begin(), record.lists.end(), starts.begin(), header, std::plus{}, aligned);
    const auto size = starts.empty() ? header : starts.back() + aligned(record.lists.back());
    return scheduling::buffer(memory, size, MTLResourceStorageModeShared).transform([&](id<MTLBuffer> made) {
        Uploaded held{.buffer = made, .starts = std::move(starts)};
        const auto contents = data::outcomes::borrowed(static_cast<std::byte*>(made.contents), made.length);
        std::ranges::copy(record.record, contents.begin());
        std::ranges::for_each(std::views::zip(record.lists, held.starts), [&](const auto& row) {
            const auto& [list, start] = row;
            std::ranges::copy(list, contents.subspan(start).begin());
        });
        std::ranges::for_each(record.links, [&](const List_link& link) {
            const auto address = record.lists[link.target - 1U].empty() ? std::uint64_t{} : made.gpuAddress + held.starts[link.target - 1U];
            put(contents.subspan(held.offset({.list = link.block, .offset = link.offset})), address);
        });
        std::ranges::for_each(record.pictures, [&](const Picture_slot& picture) {
            auto slot = got<field_picture_slot>(record.at(picture.at));
            const auto texture = texture_of(slot);
            slot.texture = texture != nil ? std::bit_cast<void*>(texture.gpuResourceID) : nullptr;
            slot.path = nullptr;
            put(contents.subspan(held.offset(picture.at)), slot);
        });
        return held;
    });
}

auto Library::rows(id<MTLTexture> _Nullable texture, std::uint64_t mask, MTLTextureUsage usage) const -> bool {
    return texture == nil
               ? mask == 0U
               : mask != 0U && std::bit_width(mask) <= material_texel_rows && accepts(texture, usage, MTLDataTypeFloat, MTLTextureType2DArray)
                     && (texture.pixelFormat == MTLPixelFormatRGBA32Float || texture.pixelFormat == MTLPixelFormatRGBA16Float) && texture.arrayLength >= static_cast<std::size_t>(std::popcount(mask));
}

// --- [ERRORS]

auto answered(std::optional<void* _Nullable&> error, std::expected<void, Failure> outcome) noexcept -> scheduling_status {
    const auto status = outcome ? scheduling_status_done : static_cast<scheduling_status>(outcome.error().cause);
    std::ranges::for_each(error, [&](void* _Nullable& into) {
#ifdef __OBJC__
        const auto diagnostic = [](const Failure& refusal) static {
            NSMutableDictionary<NSErrorUserInfoKey, id>* const details = [NSMutableDictionary new];
            details[@SCHEDULING_ERROR_CONTROL_KEY] = refusal.place.empty() ? nil : @(refusal.place.c_str());
            details[@"MaterialMessage"] = [NSData dataWithBytes:refusal.message.c_str() length:refusal.message.size() + 1U];
            details[@"MaterialPlace"] = [NSData dataWithBytes:refusal.place.c_str() length:refusal.place.size() + 1U];
            return scheduling::error_of(refusal, details);
        };
        into = outcome ? nullptr : (__bridge_retained void*)diagnostic(outcome.error());
#else
        into = outcome ? nullptr : new(std::nothrow) Failure{std::move(outcome.error())};
#endif
    });
    return status;
}

extern "C" auto material_error_read(const void* error) noexcept -> material_diagnostic {
#ifdef __OBJC__
    NSDictionary<NSErrorUserInfoKey, id>* const details = ((__bridge NSError*)error).userInfo;
    NSData* const text = details[@"MaterialMessage"];
    NSData* const spot = details[@"MaterialPlace"];
    const auto* const message = static_cast<const char*>(text.bytes);
    const auto* const place = static_cast<const char*>(spot.bytes);
    const auto number = [&](const char* key, double absent = 0.0) {
        NSString* const named = @(key);
        NSNumber* const value = details[named];
        return value != nil ? value.doubleValue : absent;
    };
#else
    const auto& refusal = *static_cast<const Failure*>(error);
    const auto* const message = refusal.message.c_str();
    const auto* const place = refusal.place.c_str();
    const auto number = [&](std::string_view key, double absent = 0.0) {
        const auto found = std::ranges::find(refusal.details, key, &scheduling::Detail::key);
        return found != refusal.details.end() && std::holds_alternative<double>(found->value) ? std::get<double>(found->value) : absent;
    };
#endif
    return {
        .refusal = static_cast<material_refusal>(number(Refusal::key)),
        .row = static_cast<std::uint32_t>(number(SCHEDULING_ERROR_ROW_KEY, -1.0) + 1.0),
        .message = message,
        .place = place,
        .least = number(SCHEDULING_ERROR_LEAST_KEY),
        .most = number(SCHEDULING_ERROR_MOST_KEY),
        .value = number(SCHEDULING_ERROR_VALUE_KEY)
    };
}

extern "C" auto material_error_destroy(void* _Nullable error) noexcept -> void {
#ifdef __OBJC__
    static_cast<void>((__bridge_transfer NSError*)error);
#else
    delete static_cast<Failure*>(error);
#endif
}

// --- [INTERFACE]

extern "C" auto material_interface_verify(uint64_t digest) noexcept -> scheduling_status { return digest == materials_interface_digest ? scheduling_status_done : scheduling_status_unsupported; }

extern "C" auto material_interface_read() noexcept -> const material_interface* {
#define MATERIAL_ADDRESS(name) .name = material_##name,
    static constexpr material_interface functions{MATERIAL_OPERATIONS(MATERIAL_ADDRESS)};
#undef MATERIAL_ADDRESS
    return &functions;
}

extern "C" auto material_library_open(METAL_OBJECT(MTL4CommandQueue) _Nullable queue,
    const material_source* _Nullable shaders,
    size_t count,
    const scheduling_opening* _Nullable opening,
    material_library* _Nullable* _Nonnull library,
    void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return answered(data::outcomes::borrowed(error), contain([&] -> std::expected<void, Failure> {
        auto stated = Opening::of(data::outcomes::borrowed(opening), {}, materials_interface_digest);
        stated.kept = stated.kept.value_or(0U);
        return opened(id<MTL4CommandQueue>{queue}, data::outcomes::borrowed(shaders, count), std::move(stated)).transform([&](std::unique_ptr<material_library> made) { *library = made.release(); });
    }));
}

extern "C" auto material_library_usage_read(const material_library* library) noexcept -> scheduling_usage { return library->state != nullptr ? library->state->queue->usage() : scheduling_usage{}; }

extern "C" auto material_library_destroy(material_library* _Nullable library) noexcept -> void { std::default_delete<material_library>{}(library); }

// --- [COMPILED_PROGRAMS]

extern "C" auto material_design_compile(const material_design* design,
    METAL_OBJECT(MTLTexture) _Nullable const* _Nullable textures,
    size_t texture_count,
    void* _Nullable backing,
    material_program* _Nullable* _Nonnull program,
    void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return answered(data::outcomes::borrowed(error), contain([&] -> std::expected<void, Failure> {
        const auto* const library = static_cast<const Library*>(design->host.get());
        const auto compile = [&](Built made) {
#ifdef __OBJC__
            const auto owner = (__bridge id<NSObject>)backing;
#else
            const id<NSObject> owner{backing};
#endif
            return compile_program(*library, std::move(made), owner).transform([&](auto compiled) { *program = compiled.release(); });
        };
        return library == nullptr ? std::expected<void, Failure>{failure(Cause::unsupported, "the library was opened without a device")}
                                  : bound(*design, {.textures = textures, .texture_count = texture_count}).and_then(compile);
    }));
}

extern "C" auto material_program_graph_read(const material_program* program) noexcept -> const material_graph* { return &program->state->surfaces.graph; }

extern "C" auto material_program_destroy(material_program* _Nullable program) noexcept -> void { std::default_delete<material_program>{}(program); }

}
