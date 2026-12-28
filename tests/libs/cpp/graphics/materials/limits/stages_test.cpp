#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <format>
#include <functional>
#include <map>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "graphics/materials/interface.h"
#include "graphics/materials/interface_digest.h"
#include "graphics/scheduling/pace.h"
#include "stages.hpp"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Answer {
    material_status status{};
    material_refusal refusal{};
    std::string message{};
    std::string place{};
};

struct Control {
    std::string path;
    const material_parameter* parameter;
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

constexpr std::array sites{Site{.at = {0.0F, 0.0F, 0.0F}, .texel = 1e-4F}, Site{.at = {0.137F, 0.731F, 0.0F}, .texel = 1e-3F}, Site{.at = {-41.7F, 28.3F, 0.0F}, .texel = 1.0F}};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [INTERFACE]

template <typename Item>
auto span_of(const Item* first, std::size_t count) -> std::span<const Item> {
#pragma clang unsafe_buffer_usage begin
    return {first, count};
#pragma clang unsafe_buffer_usage end
}

auto answered(std::invocable<const material_error**> auto call) -> Answer {
    const material_error* error{};
    const auto status = call(&error);
    const std::unique_ptr<const material_error, std::constant_wrapper<material_error_destroy>> held{error};
    return held != nullptr ? Answer{.status = status, .refusal = held->refusal, .message = held->message, .place = held->place} : Answer{.status = status};
}

auto finished(std::invocable<const material_error**> auto call) -> void {
    const auto answer = answered(call);
    CAPTURE(answer.place, answer.message);
    REQUIRE(answer.status == material_status_done);
}

template <typename Made, auto Destroy>
auto made_by(std::invocable<Made**, const material_error**> auto call) -> std::unique_ptr<Made, std::constant_wrapper<Destroy>> {
    Made* made{};
    finished([&](const material_error** error) { return call(&made, error); });
    return std::unique_ptr<Made, std::constant_wrapper<Destroy>>{made};
}

auto library() -> const material_library& {
    [[clang::no_destroy]] static const auto opened = made_by<material_library, material_library_destroy>(
        [](material_library** made, const material_error** error) static { return material_library_open(materials_interface_digest, nullptr, nullptr, 0U, nullptr, made, error); });
    return *opened;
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
        const auto inside = [&](std::span<const std::byte> entries, std::size_t count, bool counted) {
            const auto& part = stage_named(parameter.part);
            return std::views::indices(count)
                   | std::views::filter([=](std::size_t index) { return index == 0U || index + 1U == count; })
                   | std::views::transform([&](std::size_t index) { return controls_of(part, entries.subspan(index * part.size), name(index, counted) + "."); })
                   | std::views::join
                   | std::ranges::to<std::vector>();
        };
        const auto count = std::size_t{std::max(parameter.count, 1U)};
        const bool counted = parameter.count > 0U;
        switch (parameter.kind) {
        case material_parameter_kind_number:
        case material_parameter_kind_color:
        case material_parameter_kind_choice:
            return std::views::indices(count)
                   | std::views::transform([&](std::size_t index) { return Control{.path = name(index, counted), .parameter = &parameter}; })
                   | std::ranges::to<std::vector>();
        case material_parameter_kind_part:
            return inside(place, count, counted);
        case material_parameter_kind_rows: {
            std::array<std::byte, sizeof(Rows)> bytes{};
            std::ranges::copy(place.first(bytes.size()), bytes.begin());
            const auto rows = std::bit_cast<Rows>(bytes);
            return inside(span_of(rows.first, rows.count * stage_named(parameter.part).size), rows.count, true);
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
    std::ranges::sort(values);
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
    return {.look = look, .design = std::move(design), .place = node.place, .controls = controls_of(stage_named(node.stage), span_of(static_cast<const std::byte*>(node.record), node.size))};
}

auto look_of(const material_stage& stage, const material_preset& preset) -> Subject {
    const auto stages = listed<material_library_stages_read, material_stage>();
    const auto& ground =
        *std::ranges::find_if(stages, [](const material_stage& held) static { return held.role == material_role_substance && held.preset_count > 0U && held.presets->field_count == 0U; });
    const bool joins = stage.role == material_role_join;
    std::vector nodes(joins ? 3U : 1U, *ground.presets->node);
    nodes.back() = *preset.node;
    nodes.back().before = joins ? 1U : 0U;
    nodes.back().second = joins ? 2U : 0U;
    const material_graph graph{.nodes = nodes.data(), .count = nodes.size(), .fields = preset.fields, .field_count = preset.field_count};
    CAPTURE(stage.name, preset.name);
    auto design = made_by<material_design, material_design_destroy>([&](material_design** made, const material_error** error) { return material_design_create(&library(), &graph, made, error); });
    const auto& read = *material_design_graph_read(design.get());
    return subject_of(preset.name, std::move(design), span_of(read.nodes, read.count).back());
}

auto looks(const material_stage& stage) -> std::vector<Subject> {
    return span_of(stage.presets, stage.preset_count) | std::views::transform([&](const material_preset& preset) { return look_of(stage, preset); }) | std::ranges::to<std::vector>();
}

auto laid_in(const material_stage& stage, const material_chain& chain) -> std::optional<Subject> {
    auto design = made_by<material_design, material_design_destroy>(
        [&](material_design** made, const material_error** error) { return material_design_read(&library(), chain.text, std::string_view{chain.text}.size(), made, error); });
    const auto& graph = *material_design_graph_read(design.get());
    const auto nodes = span_of(graph.nodes, graph.count);
    const auto node = std::ranges::find(nodes, std::string_view{stage.name}, [](const material_node& held) static { return std::string_view{held.stage}; });
    return graph.image_count == 0U && node != nodes.end() ? std::optional{subject_of(chain.name, std::move(design), *node)} : std::nullopt;
}

auto edited(const Subject& subject, const Control& control, material_edit edit) -> Changed {
    const auto place = std::format("{}.{}", subject.place, control.path);
    edit.place = place.c_str();
    material_design* changed{};
    auto answer = answered([&](const material_error** error) { return material_design_edit(subject.design.get(), &edit, 1U, &changed, error); });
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
    return made_by<material_program, material_program_destroy>(
        [&](material_program** made, const material_error** error) { return material_design_compile(&design, nullptr, 0U, nullptr, made, error); });
}

auto measured(material_program& program, const Site& site, std::uint32_t side) {
    constexpr scheduling_pace alone{.share = 0.001F};
    const material_domain domain{.placement = {.origin = site.at, .texel = site.texel}, .width = side, .height = side, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp};
    const auto bake = made_by<material_bake, material_bake_destroy>(
        [&](material_bake** made, const material_error** error) { return material_bake_create(&program, nullptr, &domain, nullptr, 0.0F, alone, made, error); });
    material_measure measure{};
    finished([&](const material_error** error) { return material_bake_measure(bake.get(), 0U, 0U, nullptr, nullptr, &measure, error); });
    return std::bit_cast<std::array<std::array<float, sizeof(material_texel) / sizeof(float)>, 2>>(std::array{measure.least, measure.most});
}

auto outside(const material_design& design, const Site& site) -> std::string {
    const auto bounds = measured(*compiled(design), site, 4U);
    const auto told = [&](const material_channel& channel) {
        const auto size = [](float bound) static { return std::isfinite(bound) ? std::abs(bound) : 0.0F; };
        const float half_step = 0x1p-11F * std::max(size(channel.least), size(channel.most));
        const auto values =
            std::views::indices(bounds.size() * channel.lanes) | std::views::transform([&](std::size_t at) { return bounds.at(at % bounds.size()).at(channel.property + at / bounds.size()); });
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

// --- [LAWS] ----------------------------------------------------------------------------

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
            std::ranges::for_each(values.empty() ? std::vector<double>{} : std::vector{values.front(), values.back()}, [&](double value) {
                const auto changed = with(subject, control, value);
                CAPTURE(control.path, value, changed.answer.message);
                CHECK((changed.answer.status == material_status_done || (changed.answer.refusal == material_refusal_outside && !changed.answer.place.contains(control.path))));
                expect_bounded(changed, sites[static_cast<std::size_t>(at + index) % sites.size()]);
            });
        });
    });
}

auto limits::expect_refused_past_limits(std::string_view stage) -> void {
    const auto subject = look_of(stage_named(stage), *stage_named(stage).presets);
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
    const auto subject = look_of(stage_named(stage), *stage_named(stage).presets);
    std::ranges::for_each(subject.controls, [&](const Control& control) {
        std::ranges::for_each(std::array{1e30, -1e30}, [&](double value) {
            CAPTURE(control.path, value);
            expect_bounded(led(subject, control, value), sites.front());
        });
    });
    SUCCEED();
}

auto limits::expect_controls_shown(std::string_view stage) -> void {
    constexpr std::uint32_t side = 32U;
    const auto& record = stage_named(stage);
    const std::array views{Site{.at = {}, .texel = record.width / float{side}}, sites[1], sites[0]};
    std::map<std::string, bool> shown;
    const auto look = [&](const Subject& subject) {
        const auto seen_in = [&](const material_design& design) {
            const auto program = compiled(design);
            return views | std::views::transform([&](const Site& site) { return measured(*program, site, side); }) | std::ranges::to<std::vector>();
        };
        const auto still = seen_in(*subject.design);
        std::ranges::for_each(subject.controls, [&](const Control& control) {
            auto path = control.path;
            std::erase_if(path, [](char letter) static { return letter >= '0' && letter <= '9'; });
            bool& seen = shown[path];
            const auto changes = [&](double value) {
                const auto changed = with(subject, control, value);
                return changed.design != nullptr && seen_in(*changed.design) != still;
            };
            seen = seen || std::ranges::any_of(settings(*control.parameter), changes);
        });
    };
    std::ranges::for_each(looks(record), look);
    std::ranges::for_each(listed<material_library_chains_read, material_chain>(), [&](const material_chain& chain) {
        const auto laid = std::ranges::all_of(shown | std::views::values, std::identity{}) ? std::nullopt : laid_in(record, chain);
        std::ranges::for_each(laid, look);
    });
    std::ranges::for_each(shown, [](const auto& control) static {
        CAPTURE(control.first);
        CHECK(control.second);
    });
    SUCCEED();
}
