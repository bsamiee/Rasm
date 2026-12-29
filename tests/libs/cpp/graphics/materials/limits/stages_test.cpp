#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <format>
#include <initializer_list>
#include <map>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/bake.h"
#include "graphics/materials/design.h"
#include "graphics/materials/library.h"
#include "graphics/materials/limits/answers.hxx"
#include "graphics/materials/limits/stages.hxx"
#include "graphics/materials/stage.h"
#include "graphics/materials/texel.h"
#include "graphics/scheduling/pace.h"
#include "graphics/scheduling/queue.h"
#include "graphics/shading/textures.h"

namespace {

using material::Answer;
using material::answered;
using material::design_of;
using material::finished;
using material::library;
using material::made_by;

// --- [TYPES] ---------------------------------------------------------------------------

struct Control {
    std::string path;
    const material_parameter* parameter;
    std::span<const std::byte> bytes;
};

struct Site {
    packed_float3 at;
    float texel;
};

struct Rows {
    const std::byte* first;
    std::uint32_t count;
};

struct Subject {
    std::string_view look;
    std::unique_ptr<material_design, std::constant_wrapper<material_design_destroy>> design;
    std::string place;
    std::vector<Control> controls;
};

struct Changed {
    std::unique_ptr<material_design, std::constant_wrapper<material_design_destroy>> design;
    Answer answer;
};

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array sites{
    Site{.at = {.x = 0.0F, .y = 0.0F, .z = 0.0F}, .texel = 1e-4F}, Site{.at = {.x = 0.137F, .y = 0.731F, .z = 0.0F}, .texel = 1e-3F}, Site{.at = {.x = -41.7F, .y = 28.3F, .z = 0.0F}, .texel = 1.0F}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [INTERFACE]

template <typename Item>
auto span_of(const Item* first, std::size_t count) -> std::span<const Item> {
#pragma clang unsafe_buffer_usage begin
    return {first, count};
#pragma clang unsafe_buffer_usage end
}

template <auto Read, typename Item>
auto listed() -> std::span<const Item> {
    const Item* first{};
    const auto count = Read(&library(), &first);
    return span_of(first, count);
}

auto stage_named(std::string_view name) -> const material_stage& {
    return *std::ranges::find(listed<material_library_stages_read, material_stage>(), name, [](const material_stage& stage) static { return std::string_view{stage.name}; });
}

// --- [CONTROLS]

auto controls_of(const material_stage& record, std::span<const std::byte> held, const std::string& prefix = {}) -> std::vector<Control> {
    const auto controls_in = [&](const material_parameter& parameter) -> std::vector<Control> {
        const auto place = held.subspan(parameter.offset);
        const auto name = [&](std::size_t index, bool counted) { return prefix + (counted ? std::format("{}[{}]", parameter.name, index) : std::string{parameter.name}); };
        const auto inside = [&](const Rows& rows, bool counted) {
            const auto nested = [&](const material_stage& part) {
                const auto entries = span_of(rows.first, std::size_t{rows.count} * part.size);
                const auto used = [&] {
                    const auto last = std::ranges::find_last_if(entries, [](std::byte value) static { return value != std::byte{}; });
                    return last.empty() ? 0UZ : 1UZ + static_cast<std::size_t>(last.begin() - entries.begin()) / part.size;
                };
                const auto count = parameter.kind == material_parameter_kind_part && counted ? used() : std::size_t{rows.count};
                return std::views::indices(count)
                       | std::views::filter([=](std::size_t index) { return index == 0U || index + 1U == count; })
                       | std::views::transform([&](std::size_t index) { return controls_of(part, entries.subspan(index * part.size), name(index, counted) + "."); })
                       | std::views::join
                       | std::ranges::to<std::vector>();
            };
            return data::outcomes::borrowed(parameter.part).transform([&](const char& first) { return nested(stage_named(&first)); }).value_or(std::vector<Control>{});
        };
        const auto count = std::size_t{std::max(parameter.count, 1U)};
        const bool counted = parameter.count > 0U;
        switch (parameter.kind) {
        case material_parameter_kind_number:
        case material_parameter_kind_color:
        case material_parameter_kind_choice: {
            const auto size = parameter_scalar_size(parameter.scalar) * parameter.lanes;
            return std::views::indices(count)
                   | std::views::transform([&](std::size_t index) { return Control{.path = name(index, counted), .parameter = &parameter, .bytes = place.subspan(index * size, size)}; })
                   | std::ranges::to<std::vector>();
        }
        case material_parameter_kind_part:
            return inside({.first = place.data(), .count = std::max(parameter.count, 1U)}, counted);
        case material_parameter_kind_rows: {
            std::array<std::byte, sizeof(Rows)> bytes{};
            std::ranges::copy(place.first(bytes.size()), bytes.begin());
            const auto rows = std::bit_cast<Rows>(bytes);
            return inside(rows, true);
        }
        case material_parameter_kind_entry:
        case material_parameter_kind_surface:
        case material_parameter_kind_field:
        case material_parameter_kind_word:
        case material_parameter_kind_picture:
        case material_parameter_kind_guide:
        case material_parameter_kind_response:
            return {};
        }
        std::unreachable();
    };
    return span_of(record.parameters, record.parameter_count)
           | std::views::filter([](const material_parameter& parameter) static { return (parameter.flags & material_parameter_flags_supplied) == 0U; })
           | std::views::transform(controls_in)
           | std::views::join
           | std::ranges::to<std::vector>();
}

auto settings(const material_parameter& parameter) -> std::vector<double> {
    const bool shared = (parameter.flags & material_parameter_flags_share) != 0U;
    const std::array numbers{parameter.least, parameter.usual_least, parameter.usual_most, shared ? 1.0 : parameter.most};
    const auto choices = span_of(parameter.cases, parameter.case_count) | std::views::transform([](const material_case& choice) static { return static_cast<double>(choice.value); });
    auto values =
        parameter.case_count > 0U ? choices | std::ranges::to<std::vector>() : numbers | std::views::filter([](double value) static { return std::isfinite(value); }) | std::ranges::to<std::vector>();
    const bool flags = (parameter.flags & material_parameter_flags_combined) != 0U;
    const auto mask = std::ranges::fold_left(span_of(parameter.cases, parameter.case_count), std::int64_t{}, [](std::int64_t bits, const material_case& entry) static { return bits | entry.value; });
    values.append_range(std::array{0.0, static_cast<double>(mask)} | std::views::take(flags ? 2 : 0));
    std::ranges::sort(values);
    values.erase(std::ranges::unique(values).begin(), values.end());
    return values;
}

auto past(const material_parameter& parameter) -> std::vector<double> {
    const bool real = parameter.scalar == parameter_scalar_float32;
    const auto choices = settings(parameter);
    const auto [least, most] = parameter.case_count > 0U ? std::pair{choices.front(), choices.back()} : std::pair{parameter.least, parameter.most};
    const auto next = [real](double at, double way) { return real ? static_cast<double>(std::nextafter(static_cast<float>(at), static_cast<float>(way))) : at + std::copysign(1.0, way); };
    auto values = std::array{std::pair{least, -HUGE_VAL}, std::pair{most, HUGE_VAL}}
                  | std::views::filter([](const auto& end) static { return std::isfinite(end.first); })
                  | std::views::transform([&](const auto& end) { return next(end.first, end.second); })
                  | std::ranges::to<std::vector>();
    values.append_range(real ? std::vector{std::nan("")} : std::vector<double>{});
    return values;
}

// --- [DESIGNS]

auto subject_of(std::string_view look, std::unique_ptr<material_design, std::constant_wrapper<material_design_destroy>> design, const material_node& node) -> Subject {
    const char* const place = node.place;
    return {.look = look, .design = std::move(design), .place = place, .controls = controls_of(stage_named(node.stage), span_of(static_cast<const std::byte*>(node.record), node.size))};
}

auto look_of(const material_stage& stage, std::size_t index = 0U) -> Subject {
    const auto preset = stage.preset_count > 0U ? std::string_view{stage.presets[index].name} : std::string_view{};
    const auto stages = listed<material_library_stages_read, material_stage>();
    const auto& ground =
        *std::ranges::find_if(stages, [](const material_stage& held) static { return held.role == material_role_substance && held.preset_count > 0U && held.presets->field_count == 0U; });
    const auto laid = [](const material_stage& held, std::string_view look, std::string_view input) static { return std::format(R"({{"stage": "{}", "base": "{}"{}}})", held.name, look, input); };
    const auto below = laid(ground, ground.presets->name, {});
    const auto steps = stage.role == material_role_join ? std::format("{}, {}", below, laid(stage, preset, std::format(R"(, "with": {})", below))) : laid(stage, preset, {});
    CAPTURE(stage.name, preset);
    auto design = design_of(std::format(R"({{"formed": [{}]}})", steps));
    const auto& read = *material_design_graph_read(design.get());
    return subject_of(preset, std::move(design), span_of(read.nodes, read.count).back());
}

auto looks(const material_stage& stage) -> std::vector<Subject> {
    return std::views::indices(std::max(stage.preset_count, 1UZ)) | std::views::transform([&](std::size_t index) { return look_of(stage, index); }) | std::ranges::to<std::vector>();
}

auto laid_in(const material_stage& stage, const material_chain& chain) -> std::optional<Subject> {
    auto design = design_of(chain.text);
    const auto& graph = *material_design_graph_read(design.get());
    const auto nodes = span_of(graph.nodes, graph.count);
    const auto node = std::ranges::find(nodes, std::string_view{stage.name}, [](const material_node& held) static { return std::string_view{held.stage}; });
    return graph.image_count == 0U && node != nodes.end() ? std::optional{subject_of(chain.name, std::move(design), *node)} : std::nullopt;
}

auto edited(const Subject& subject, const Control& control, material_edit edit) -> Changed {
    const auto place = std::format("{}.{}", subject.place, control.path);
    edit.place = place.c_str();
    material_design* changed{};
    auto answer = answered([&](void** error) { return material_design_edit(subject.design.get(), &edit, 1U, &changed, error); });
    return {.design{changed}, .answer = std::move(answer)};
}

auto with(const Subject& subject, const Control& control, double value) -> Changed {
    const std::vector lanes(control.parameter->lanes, value);
    return edited(subject, control, {.value = lanes.data(), .count = lanes.size(), .kind = material_edit_kind_lanes});
}

auto led(const Subject& subject, const Control& control, double value) -> Changed {
    const auto text = std::format(R"({{"field": {{"stage": "field_value", "value": {}}}}})", value);
    return edited(subject, control, {.value = text.data(), .count = text.size(), .kind = material_edit_kind_text});
}

// --- [SURFACES]

auto compiled(const material_design& design) {
    return made_by<material_program, material_program_destroy>([&](material_program** made, void** error) { return material_design_compile(&design, nullptr, 0U, nullptr, made, error); });
}

auto measured(material_program& program, const Site& site, std::uint32_t side) {
    constexpr scheduling_pace alone{.share = 0.001F};
    const auto center = [&](std::uint32_t index) { return (static_cast<float>(index) + 0.5F) * site.texel; };
    const auto sample = [&](std::uint32_t index) { return packed_float4{site.at.x + center(index % side), site.at.y + center(index / side), site.at.z, 1.0F}; };
    const bool fields = material_program_graph_read(&program)->field_count > 0U;
    auto positions = std::views::indices(fields ? side * side : 0U) | std::views::transform(sample) | std::ranges::to<std::vector>();
    shading_texture_memory points{.first = positions.data(), .width = side, .height = side, .lanes = 4U, .scalar = shading_texture_scalar_float32};
    const material_domain domain{
        .placement = {.origin = site.at, .texel = site.texel},
        .positions = fields ? &points : nullptr,
        .width = side,
        .height = side,
        .across = shading_texture_wrap_clamp,
        .down = shading_texture_wrap_clamp
    };
    const auto bake =
        made_by<material_bake, material_bake_destroy>([&](material_bake** made, void** error) { return material_bake_create(&program, nullptr, &domain, nullptr, 0.0F, alone, made, error); });
    material_measure measure{};
    finished([&](void** error) { return material_bake_measure(bake.get(), 0U, 0U, nullptr, nullptr, &measure, error); });
    return std::bit_cast<std::array<std::array<float, sizeof(material_texel) / sizeof(float)>, 2>>(std::array{measure.least, measure.most});
}

auto outside(const material_design& design, const Site& site) -> std::string {
    const auto bounds = measured(*compiled(design), site, 4U);
    const auto told = [&](const material_channel& channel) {
        const auto size = [](float bound) static { return std::isfinite(bound) ? std::abs(bound) : 0.0F; };
        const float half_step = 0x1p-11F * std::max(size(channel.least), size(channel.most));
        const auto values =
            std::views::indices(bounds.size() * channel.lanes) | std::views::transform([&](std::size_t at) { return bounds[at % bounds.size()][channel.property + at / bounds.size()]; });
        const auto found = std::ranges::find_if_not(values, [&](float value) { return std::isfinite(value) && value >= channel.least - half_step && value <= channel.most + half_step; });
        return found == values.end() ? std::string{} : std::format("{} is {}, outside {} to {}; ", channel.name, *found, channel.least, channel.most);
    };
    return listed<material_library_channels_read, material_channel>()
           | std::views::filter([&](const material_channel& channel) { return channel.property + channel.lanes <= bounds.front().size(); })
           | std::views::transform(told)
           | std::views::join
           | std::ranges::to<std::string>();
}

auto expect_bounded(const Changed& changed, const Site& site) -> void {
    CAPTURE(site.texel, changed.answer.message);
    CHECK((changed.design != nullptr ? outside(*changed.design, site) : std::string{}) == "");
}

}

// --- [LAWS]

auto limits::expect_bounded_at_limits(std::string_view stage) -> void {
    std::ranges::for_each(std::views::enumerate(looks(stage_named(stage))), [](const auto& row) static {
        const auto& [at, subject] = row;
        CAPTURE(subject.look);
        std::ranges::for_each(sites, [&](const Site& site) {
            CAPTURE(site.texel);
            CHECK(outside(*subject.design, site) == "");
        });
        std::ranges::for_each(std::views::enumerate(subject.controls), [&](const auto& entry) {
            const auto& [index, control] = entry;
            const auto values = settings(*control.parameter);
            const auto ends = values.size() < 2U ? values : std::vector{values.front(), values.back()};
            std::ranges::for_each(ends, [&](double value) {
                const auto changed = with(subject, control, value);
                CAPTURE(control.path, value, changed.answer.message);
                CHECK((changed.answer.status == scheduling_status_done || (changed.answer.refusal == material_refusal_outside && !changed.answer.place.contains(control.path))));
                expect_bounded(changed, sites[static_cast<std::size_t>(at + index) % sites.size()]);
            });
        });
    });
}

auto limits::expect_refused_past_limits(std::string_view stage) -> void {
    const auto subject = look_of(stage_named(stage));
    std::ranges::for_each(subject.controls, [&](const Control& control) {
        std::ranges::for_each(past(*control.parameter), [&](double value) {
            const auto [design, answer] = with(subject, control, value);
            CAPTURE(control.path, value, answer.place, answer.message);
            CHECK(design == nullptr);
            CHECK(answer.refusal == material_refusal_outside);
            CHECK(answer.place.contains(control.path));
        });
    });
    SUCCEED();
}

auto limits::expect_bounded_behind_fields(std::string_view stage) -> void {
    const auto subject = look_of(stage_named(stage));
    std::ranges::for_each(subject.controls, [&](const Control& control) {
        std::ranges::for_each(std::array{1e30, -1e30}, [&](double value) {
            CAPTURE(control.path, value);
            expect_bounded(led(subject, control, value), sites.front());
        });
    });
    SUCCEED();
}

auto limits::expect_controls_shown(std::string_view stage, std::initializer_list<std::string_view> chains, std::initializer_list<std::string_view> varying) -> void {
    constexpr std::uint32_t side = 8U;
    const auto& record = stage_named(stage);

    struct Observation {
        bool varies{};
        bool readable{};
        bool visible{};

        auto shown() const -> bool { return visible || (!varies && readable); }
    };

    std::map<std::string, Observation> shown;
    const auto visible_stage = [&] { return std::ranges::any_of(shown | std::views::values, &Observation::visible); };
    const auto look = [&](const Subject& subject, std::uint32_t extent) {
        const std::array views{Site{.at = {}, .texel = record.width / static_cast<float>(extent)}, sites[1], sites[0], Site{.at = {}, .texel = sites[1].texel}};
        std::optional<decltype(compiled(*subject.design))> original;
        std::array<std::optional<decltype(measured(**original, views.front(), extent))>, views.size()> baseline{};
        const auto observe = [&](material_program& program, Observation& observed) {
            std::ranges::for_each(std::views::indices(views.size()) | std::views::take_while([&](std::size_t) { return !observed.visible; }), [&](std::size_t index) {
                auto& still = baseline[index];
                const auto before = [&] {
                    const auto& program_before = original ? *original : original.emplace(compiled(*subject.design));
                    return still.emplace(measured(*program_before, views[index], extent));
                };
                observed.visible = measured(program, views[index], extent) != (still ? *still : before());
            });
        };
        std::ranges::for_each(subject.controls, [&](const Control& control) {
            auto path = control.path;
            std::erase_if(path, [](char letter) static { return letter >= '0' && letter <= '9'; });
            auto& observed = shown[path];
            observed.varies = std::ranges::binary_search(varying, path);
            const auto readable = [&](const material_design& design) {
                const auto& graph = *material_design_graph_read(&design);
                const auto same = [&](const material_node& node) {
                    return stage == node.stage && data::outcomes::borrowed(node.place).transform([&](const char& first) { return subject.place == &first; }).value_or(false);
                };
                return std::ranges::any_of(span_of(graph.nodes, graph.count) | std::views::filter(same), [&](const material_node& node) {
                    const auto controls = controls_of(record, span_of(static_cast<const std::byte*>(node.record), node.size));
                    const auto own = std::ranges::find(controls, control.path, &Control::path);
                    return own != controls.end() && !std::ranges::equal(own->bytes, control.bytes);
                });
            };
            const auto needed = [&](double) { return !observed.visible && (!observed.shown() || !visible_stage()); };
            const auto change = [&](double value) {
                const auto changed = with(subject, control, value);
                observed.readable = observed.readable || (!observed.varies && changed.design != nullptr && readable(*changed.design));
                const auto program = data::outcomes::borrowed(changed.design.get()).transform(compiled);
                std::ranges::for_each(program, [&](const auto& made) { observe(*made, observed); });
            };
            const auto& parameter = *control.parameter;
            const auto values = settings(parameter);
            const auto interior = [&](double value) {
                return parameter.case_count == 0U && values.size() < 2U && parameter.least < value && value < parameter.most && !std::ranges::contains(values, value);
            };
            std::ranges::for_each(values | std::views::take_while(needed), change);
            std::ranges::for_each(std::array{0.0, 1.0, -1.0} | std::views::filter(interior) | std::views::take_while(needed), change);
        });
    };
    const auto subjects = looks(record);
    const auto preview = [&](const Subject& subject) { look(subject, side); };
    std::ranges::for_each(subjects, preview);
    const auto shipped = listed<material_library_chains_read, material_chain>();
    const auto needed = [&](const auto&) { return !visible_stage() || !std::ranges::all_of(shown | std::views::values, &Observation::shown); };
    std::ranges::for_each(chains | std::views::take_while(needed), [&](std::string_view name) {
        const auto chain = std::ranges::find(shipped, name, [](const material_chain& held) static { return std::string_view{held.name}; });
        std::ranges::for_each(laid_in(record, *chain), preview);
    });
    std::ranges::for_each(subjects | std::views::take_while(needed), [&](const Subject& subject) { look(subject, 4U * side); });
    std::ranges::for_each(shown, [](const auto& control) static {
        const auto& [path, observed] = control;
        CAPTURE(path, observed.varies, observed.readable);
        CHECK(observed.shown());
    });
    CHECK((shown.empty() || visible_stage()));
}
