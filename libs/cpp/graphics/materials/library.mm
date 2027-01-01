#include "library.hxx"

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <functional>
#include <memory>
#include <new>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include <glaze/core/meta.hpp>

#ifdef __OBJC__
#import <Foundation/NSProcessInfo.h>
#endif

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "data/outcomes/overloaded.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "graphics/materials/interface_digest.h"
#include "graphics/materials/weathering/exposure.h"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/objects.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/queue.h"
#include "graphics/scheduling/queue.hxx"
#include "graphics/scheduling/transients.hxx"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/lowering.h"
#include "graphics/shading/fields/pictures.h"

#include "catalog.hxx"
#include "composition.h"
#include "design.h"
#include "design.hxx"
#include "following.hxx"
#include "interface.h"
#include "library.h"
#include "loss.h"
#include "records.hxx"
#include "stage.h"
#include "texel.h"

using data::outcomes::each;
using graphics::scheduling::Cause;
using graphics::scheduling::Failure;
using graphics::scheduling::failure;
using graphics::scheduling::Opening;
using graphics::scheduling::Pass;
using graphics::scheduling::Range;
using graphics::scheduling::Schedule;

namespace graphics::materials {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LIBRARIES]

auto on_device(const material_library& library) -> std::expected<std::reference_wrapper<const Library>, Failure> {
    return library.state != nullptr ? std::expected<std::reference_wrapper<const Library>, Failure>{*library.state} : failure(Cause::unsupported, "the library was opened without a device");
}

namespace {

auto loss_kernel(const std::string& stage, material_loss kind) -> std::string { return stage + (kind == material_loss_broken ? "_moved" : "_lost"); }

}

Library::Library(const std::shared_ptr<Catalog>& listed, std::shared_ptr<scheduling::Queue> opened)
    : catalog{listed}, queue{std::move(opened)} {
    std::ranges::for_each(listed->records, [&](Definition& record) {
        auto span = record.name + "_span";
        record.span_kernel = queue->library(span) != nil ? std::move(span) : std::string{};
    });
    const auto forms = [](const Definition& record) static { return record.role != material_role_part && record.role != material_role_field; };
    std::ranges::for_each(listed->records | std::views::filter(forms), [&](Definition& stage) {
        constexpr std::array kinds{material_loss_broken, material_loss_worn};
        stage.loss = data::outcomes::find(kinds, [&](material_loss kind) { return queue->library(loss_kernel(stage.name, kind)) != nil; }).value_or(material_loss_none);
    });
}

// --- [PROGRAMS]

auto stage_kernel(std::string name, bool varied, bool losing, const Stage_parts& parts) -> scheduling::Kernel {
    const auto stated = [](std::uint32_t index, bool holds) static { return scheduling::Constant{.index = index, .value = static_cast<std::uint32_t>(holds), .type = scheduling_constant_type_bool}; };
    const auto join = parts.join.transform([](std::uint32_t mode) static { return scheduling::Constant{.index = material_join_constant, .value = mode}; });
    const auto constants = [&](bool fields, std::uint32_t mask, bool history) {
        const std::array values{
            stated(material_varied_constant, fields),
            stated(material_carried_constant, fields),
            scheduling::Constant{.index = material_absent_constant, .value = mask},
            stated(material_losses_constant, history)
        };
        return std::views::concat(values, join) | std::ranges::to<std::vector>();
    };
    return {.name = std::move(name), .constants = constants(varied, parts.absent, losing), .omitted = material_absent_constant, .general = constants(true, 0U, true)};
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
                        .kernel = {.name = own.kernel.get()},
                        .grid = {.width = 1U, .height = 1U, .depth = 1U},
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

namespace {

auto stage_parts(const Node& node) -> Stage_parts {
    const auto& definition = node.stage();
    const auto members = std::views::zip(definition.parameters, definition.parts);
    const auto named = [&](std::size_t offset) {
        return std::ranges::any_of(node.made.pictures, [&](const Picture_slot& slot) {
            const auto first = slot.at.offset + offsetof(field_picture_slot, path);
            return slot.at.list == 0U && offset >= first && offset < first + sizeof(const char*);
        });
    };
    const auto rests = [&](const Span_in_record& part) {
        const auto inside = [&](std::size_t offset) { return offset >= part.offset && offset < part.offset + part.size; };
        const auto supplied = [&](const auto& member) {
            const auto& [parameter, type] = member;
            const auto filled = [](const material_parameter& held) static { return (held.flags & material_parameter_flags_supplied) != 0U; };
            return parameter.offset == part.offset && type != nullptr && holds(*type, filled);
        };
        return std::ranges::all_of(std::views::iota(part.offset, part.offset + part.size), [&](std::size_t offset) { return node.made.record[offset] == std::byte{} || named(offset); })
               && std::ranges::none_of(node.made.executing(), [&](const field_control& control) { return control.rows == 0U && inside(control.offset); }) && std::ranges::none_of(members, supplied);
    };
    const auto absent = std::ranges::fold_left(std::views::enumerate(definition.omitted), 0U, [&](std::uint32_t held, const auto& row) {
        const auto& [bit, part] = row;
        return held | std::uint32_t{rests(part)} << static_cast<std::uint32_t>(bit);
    });
    const auto contribution = [](const Definition* _Nullable type) static { return type != nullptr && type->name == glz::name_v<material_contribution>; };
    const auto found = data::outcomes::find(members, contribution, [](const auto& member) static { return std::get<1>(member); });
    const auto join = found.transform([&](const auto& member) -> std::uint32_t {
        const auto rows = got<material_contribution_rows>(node.made.at({.offset = std::get<0>(member).offset}));
        const bool detail = std::ranges::any_of(data::outcomes::borrowed(rows), [](const material_contribution& row) static { return row.detail > 0.0F; });
        return rows.count == 0U ? material_join_whole : detail ? material_join_detailed : material_join_selected;
    });
    return {.absent = absent, .join = join};
}

auto stages_of(const Library& library, std::span<const Node> nodes, bool compile) -> std::expected<std::vector<Stage_parts>, Failure> {
    std::vector<Question> questions{};
    const auto collect = [&](const Node& node) {
        const auto parts = parts_of(node.stage(), node.made);
        const auto state = [&](const Part& part) -> std::expected<void, Failure> {
            const auto& name = part.definition->name;
            const auto property = name == glz::name_v<material_adjustment>     ? std::optional{got<material_adjustment>(node.made.at(part.at)).property}
                                  : name == glz::name_v<material_contribution> ? std::optional{got<material_contribution>(node.made.at(part.at)).property}
                                                                               : std::nullopt;
            return data::outcomes::require(!property || material_property_is_stated(*property),
                [&] { return failure(Cause::invalid, std::format("{} states {}, which a surface works out of its other properties", node.place, library.catalog->name(*property))); });
        };
        return (compile ? each(parts, state) : std::expected<void, Failure>{}).transform([&] {
            const auto spans = [](const Part& part) static { return !part.definition->span_kernel.empty(); };
            const auto ask = [&](const Part& part) { return Question{part.definition->span_kernel, node.made, part.at}; };
            questions.append_range(parts | std::views::filter(spans) | std::views::transform(ask));
            return stage_parts(node);
        });
    };
    return data::outcomes::traverse(nodes, collect).and_then([&](std::vector<Stage_parts> stages) {
        return asked(library, questions, sizeof(float)).transform([&](id<MTLBuffer> _Nullable widths) {
            const auto values = std::views::zip(questions, data::outcomes::borrowed(static_cast<const float*>(widths.contents), questions.size()));
            auto first = values.begin();
            std::ranges::for_each(std::views::indices(nodes.size()), [&](std::size_t index) {
                const auto own = [&](const auto& value) { return &std::get<0>(value).record.get() == &nodes[index].made; };
                const auto group = std::ranges::subrange{first, values.end()} | std::views::take_while(own);
                const auto [next, span] = std::ranges::fold_left_with_iter(group, 0.0F, [](float held, const auto& value) static { return std::max(held, std::get<1>(value)); });
                stages[index].span = span;
                first = next;
            });
            return std::move(stages);
        });
    });
}

MEANING("Plans what is evaluated for each stage. One storm meets a whole surface, so only its burnish can change over one") auto planned(const Built& made, std::span<const field_node> fields)
    -> std::expected<Field_plan, Failure> {
    return plan_fields(fields, made.nodes)
        .transform_error([&](const field_lowered& answer) { return field_failure(made.fields, answer); })
        .and_then([&](Field_plan plan) -> std::expected<Field_plan, Failure> {
            const auto uneven = [](const field_control& control) static { return control.rows != 0U || control.offset != offsetof(material_weathering, burnish); };
            const auto storm = data::outcomes::find(std::views::zip(made.nodes, plan.stages), [&](const auto& row) {
                const auto& [node, stage] = row;
                return node.stage().name == glz::name_v<material_weathering> && std::ranges::any_of(stage.controls, uneven);
            });
            return storm ? failure(Cause::unsupported,
                               std::get<0>(*storm).place + " follows a field that varies over the surface, and one storm meets all of it. Only burnish can. Shelter a part of it by its rain")
                         : std::expected<Field_plan, Failure>{std::move(plan)};
        });
}

}

Program::Program(
    const Library& held, Built made, std::vector<field_node> described, Field_plan plan, std::vector<Stage_parts> stages, id<NSObject> _Nullable owner, std::vector<id<MTLTexture>> textures)
    : library{held.shared_from_this()},
      backing{std::move(owner)},
      images{std::move(textures)},
      surfaces{std::move(made.nodes), std::move(made.fields), made.formed, made.seed},
      fields{std::move(described)},
      following{std::move(plan)},
      parts{std::move(stages)},
      losing{std::ranges::any_of(std::views::zip(surfaces.nodes, parts), [](const auto& row) static {
          const auto& [node, stage] = row;
          return node.stage().loss != material_loss_none || stage.span > 0.0F;
      })} {}

auto Program::make(const Library& held, Built made, id<NSObject> _Nullable owner, std::optional<std::span<const Stage_parts>> previous) -> std::expected<std::shared_ptr<const Program>, Failure> {
    std::vector<id<MTLTexture>> textures{};
    const auto bind = [&](Node& node) {
        return each(node.made.pictures, [&](const Picture_slot& picture) {
            auto bytes = node.made.at(picture.at);
            auto slot = got<field_picture_slot>(bytes);
            const auto texture = texture_of(slot);
            const auto type = texture.textureType;
            constexpr std::array forms{
                std::pair{MTLTextureType2D, field_picture_form_single}, std::pair{MTLTextureType2DArray, field_picture_form_layers}, std::pair{MTLTextureType3D, field_picture_form_volume}
            };
            const auto form = data::outcomes::find(forms, type, &std::pair<MTLTextureType, field_picture_form>::first);
            const auto unreadable = [&] {
                return failure(Cause::invalid, picture.place + " needs a readable texture of numbers on the device of the library: a picture, an array of them or a volume");
            };
            return data::outcomes::require(form && accepts(held, texture, MTLTextureUsageShaderRead, MTLDataTypeFloat, type), unreadable).transform([&] {
                const auto& image = textures.emplace_back(texture);
#ifdef __OBJC__
                slot.texture = (__bridge void*)image;
#else
                slot.texture = static_cast<void*>(image);
#endif
                slot.form = form->second;
                put(bytes, slot);
            });
        });
    };
    const auto measure = [&] {
        return previous && !previous->empty() ? std::expected<std::vector<Stage_parts>, Failure>{std::in_place, std::from_range, *previous} : stages_of(held, made.nodes, !previous);
    };
    return each(std::views::concat(made.nodes, made.fields), bind).and_then([&] {
        auto fields = field_nodes(made.fields);
        return planned(made, fields).and_then([&](Field_plan plan) {
            return measure().and_then([&](std::vector<Stage_parts> stages) {
                auto program = std::make_shared<const Program>(held, std::move(made), std::move(fields), std::move(plan), std::move(stages), std::move(owner), std::move(textures));
                return (previous ? std::expected<void, Failure>{} : program->prepare()).transform([&] { return std::move(program); });
            });
        });
    });
}

auto Program::kernel(std::size_t index, bool loss) const -> scheduling::Kernel {
    const auto& stage = surfaces.nodes[index].stage();
    return stage_kernel(loss ? loss_kernel(stage.name, stage.loss) : stage.name, !following.stages[index].controls.empty(), losing, parts[index]);
}

auto Program::prepare() const -> std::expected<void, Failure> {
    const auto stages = std::views::indices(parts.size());
    const auto loses = [this](std::size_t index) { return surfaces.nodes[index].stage().loss != material_loss_none; };
    const auto kernels = [this](bool loss) { return std::views::transform([this, loss](std::size_t index) { return kernel(index, loss); }); };
    const auto made = std::views::concat(stages | kernels(false), stages | std::views::filter(loses) | kernels(true)) | std::ranges::to<std::vector>();
    return library->queue->prepare(made);
}

// --- [RESOURCES]

auto uploaded(const scheduling::Memory& memory, const Record_bytes& record) -> std::expected<Uploaded, Failure> {
    const auto aligned = [](const std::vector<std::byte>& block) static { return scheduling::aligned(block.size(), field_alignment); };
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
            put(contents.subspan(held.offset(link.at)), address);
        });
        std::ranges::for_each(record.pictures, [&](const Picture_slot& picture) {
            auto slot = got<field_picture_slot>(record.at(picture.at));
            slot.texture = std::bit_cast<void*>(handle_of(texture_of(slot)));
            slot.path = nullptr;
            put(contents.subspan(held.offset(picture.at)), slot);
        });
        return held;
    });
}

auto accepts_rows(const Library& library, id<MTLTexture> _Nullable texture, std::uint64_t mask, MTLTextureUsage usage) -> bool {
    return texture == nil
               ? mask == 0U
               : mask != 0U && std::bit_width(mask) <= material_texel_rows && accepts(library, texture, usage, MTLDataTypeFloat, MTLTextureType2DArray)
                     && (texture.pixelFormat == MTLPixelFormatRGBA32Float || texture.pixelFormat == MTLPixelFormatRGBA16Float) && texture.arrayLength >= static_cast<std::size_t>(std::popcount(mask));
}

// --- [ERRORS]

auto answered(std::optional<void* _Nullable&> error, const std::expected<void, Failure>& outcome) noexcept -> scheduling_status {
#ifdef __OBJC__
    return scheduling::reported(error, outcome, [](const Failure& refusal) static {
        const auto bytes = [](const std::string& text) static { return [NSData dataWithBytes:text.c_str() length:text.size() + 1U]; };
        NSMutableDictionary<NSErrorUserInfoKey, id>* const details = [NSMutableDictionary new];
        details[@SCHEDULING_ERROR_CONTROL_KEY] = refusal.place.empty() ? nil : @(refusal.place.c_str());
        details[@"MaterialMessage"] = bytes(refusal.message);
        details[@"MaterialPlace"] = bytes(refusal.place);
        return scheduling::error_of(refusal, details);
    });
#else
    const auto status = outcome ? scheduling_status_done : static_cast<scheduling_status>(outcome.error().cause);
    std::ranges::for_each(error, [&](void* _Nullable& into) { into = outcome ? nullptr : new(std::nothrow) Failure{outcome.error()}; });
    return status;
#endif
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
        return data::outcomes::find(refusal.details, key, &scheduling::Detail::key)
            .and_then([](const scheduling::Detail& detail [[clang::lifetimebound]]) static { return data::outcomes::alternative<double>(detail.value); })
            .value_or(absent);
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
    const std::unique_ptr<Failure> ended{static_cast<Failure*>(error)};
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
    return answer(error, [&] {
#ifdef __OBJC__
        const bool validation = scheduling::shader_validation(NSProcessInfo.processInfo);
#else
        constexpr bool validation = false;
#endif
        auto stated = Opening::of(data::outcomes::borrowed(opening), {}, validation, materials_interface_digest);
        stated.kept = stated.kept.value_or(0U);
        auto catalog = std::make_shared<Catalog>();
        return opened(*catalog, id<MTL4CommandQueue>{queue}, data::outcomes::borrowed(shaders, count), std::move(stated)).transform([&](std::shared_ptr<scheduling::Queue> held) {
            auto state = held ? std::make_shared<const Library>(catalog, std::move(held)) : nullptr;
            *library = std::make_unique<material_library>(std::move(catalog), std::move(state)).release();
        });
    });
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
    return answer(error, [&] {
        return on_device(design->library).and_then([&](const Library& library) {
#ifdef __OBJC__
            const auto owner = (__bridge id<NSObject>)backing;
#else
            const id<NSObject> owner{backing};
#endif
            return bound(*design, {.textures = textures, .texture_count = texture_count})
                .and_then([&](Built made) { return Program::make(library, std::move(made), owner); })
                .transform([&](std::shared_ptr<const Program> compiled) { *program = std::make_unique<material_program>(std::move(compiled)).release(); });
        });
    });
}

extern "C" auto material_program_graph_read(const material_program* program) noexcept -> const material_graph* { return &program->state->surfaces.graph; }

extern "C" auto material_program_destroy(material_program* _Nullable program) noexcept -> void { std::default_delete<material_program>{}(program); }

}
