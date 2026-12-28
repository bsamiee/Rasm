#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <format>
#include <limits>
#include <map>
#include <memory>
#include <ranges>
#include <set>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "graphics/materials/interface.h"
#include "graphics/materials/interface_digest.h"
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
    double least;
    double most;
};

struct Site {
    std::string_view name;
    packed_float3 at;
    float texel;
};

struct Outlier {
    std::string_view property;
    double value;
    double least;
    double most;

    auto excess() const -> double { return std::isfinite(value) ? std::max(least - value, value - most) : HUGE_VAL; }
};

struct Rows {
    const std::byte* first;
    std::uint32_t count;
};

struct Fault {
    std::string worst;
    double excess;
    std::set<std::string_view> presets;
};

struct Changed {
    std::unique_ptr<material_design, std::constant_wrapper<material_design_destroy>> design;
    Answer answer;
};

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array sites{
    Site{.name = "the origin", .at = {0.0F, 0.0F, 0.0F}, .texel = 1e-4F},
    Site{.name = "a place inside", .at = {0.137F, 0.731F, 0.0F}, .texel = 1e-3F},
    Site{.name = "a texel of a meter", .at = {-41.7F, 28.3F, 0.0F}, .texel = 1.0F},
};

constexpr std::array far{1e30, -1e30};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [INTERFACE]

auto answered(std::invocable<const material_error**> auto call) -> Answer {
    const material_error* error{};
    const auto status = call(&error);
    const std::unique_ptr<const material_error, std::constant_wrapper<material_error_destroy>> held{error};
    return held != nullptr ? Answer{.status = status, .refusal = held->refusal, .message = held->message, .place = held->place} : Answer{.status = status};
}

auto library() -> const material_library& {
    static const auto opened = [] {
        material_library* made{};
        const auto answer = answered([&](const material_error** error) { return material_library_open(materials_interface_digest, nullptr, nullptr, 0U, nullptr, &made, error); });
        INFO(answer.message);
        REQUIRE(answer.status == material_status_done);
        return std::unique_ptr<material_library, std::constant_wrapper<material_library_destroy>>{made};
    }();
    return *opened;
}

auto stages() -> std::span<const material_stage> {
    const material_stage* first{};
    const auto count = material_library_stages_read(&library(), &first);
    return {first, count};
}

auto channels() -> std::span<const material_channel> {
    const material_channel* first{};
    const auto count = material_library_channels_read(&library(), &first);
    return {first, count};
}

auto stage_named(std::string_view name) -> const material_stage& {
    return *std::ranges::find_if(stages(), [=](const material_stage& stage) { return stage.name == name; });
}

// --- [CONTROLS]

auto names_of(const material_parameter& parameter) -> std::vector<std::string> {
    return parameter.count == 0U
               ? std::vector{std::string{parameter.name}}
               : std::views::indices(parameter.count) | std::views::transform([&](std::uint32_t index) { return std::format("{}[{}]", parameter.name, index); }) | std::ranges::to<std::vector>();
}

auto limits_of(const material_parameter& parameter) -> std::pair<double, double> {
    const auto values = std::span{parameter.cases, parameter.case_count} | std::views::transform([](const material_case& entry) { return static_cast<double>(entry.value); });
    const bool shared = (parameter.flags & material_parameter_flags_share) != 0U;
    return parameter.kind == material_parameter_kind_choice ? std::pair{std::ranges::min(values), std::ranges::max(values)} : std::pair{parameter.least, shared ? 1.0 : parameter.most};
}

auto rows_at(const std::byte* place) -> Rows {
    Rows read{};
    std::memcpy(&read.first, place, sizeof(read.first));
    std::memcpy(&read.count, place + sizeof(read.first), sizeof(read.count));
    return read;
}

auto controls_of(const material_stage& record, const std::byte* held, const std::string& prefix = {}) -> std::vector<Control> {
    const auto controls_in = [&](const material_parameter& parameter) -> std::vector<Control> {
        const auto* const place = held + parameter.offset;
        const auto named = [&](const std::string& name) {
            const auto [least, most] = limits_of(parameter);
            return Control{.path = prefix + name, .parameter = &parameter, .least = least, .most = most};
        };
        const auto inside = [&](const std::byte* first) {
            return [&, first](std::uint32_t index) {
                const auto& part = stage_named(parameter.part);
                const bool listed = parameter.kind == material_parameter_kind_rows || parameter.count > 0U;
                return controls_of(part, first + index * part.size, prefix + (listed ? std::format("{}[{}].", parameter.name, index) : std::format("{}.", parameter.name)));
            };
        };
        switch (parameter.kind) {
        case material_parameter_kind_number:
        case material_parameter_kind_color:
        case material_parameter_kind_choice:
            return names_of(parameter) | std::views::transform(named) | std::ranges::to<std::vector>();
        case material_parameter_kind_part:
            return std::views::indices(std::max(parameter.count, 1U)) | std::views::transform(inside(place)) | std::views::join | std::ranges::to<std::vector>();
        case material_parameter_kind_rows: {
            const auto [first, count] = rows_at(place);
            const auto ends = std::views::indices(count) | std::views::filter([=](std::uint32_t index) { return index == 0U || index + 1U == count; });
            return ends | std::views::transform(inside(first)) | std::views::join | std::ranges::to<std::vector>();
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
    return std::span{record.parameters, record.parameter_count}
           | std::views::filter([](const material_parameter& parameter) { return (parameter.flags & material_parameter_flags_supplied) == 0U; })
           | std::views::transform(controls_in)
           | std::views::join
           | std::ranges::to<std::vector>();
}

auto past(const Control& control) -> std::vector<double> {
    const bool real = control.parameter->scalar == parameter_scalar_float32;
    const auto next = [&](double at, double way) { return real ? static_cast<double>(std::nextafter(static_cast<float>(at), static_cast<float>(way))) : at + std::copysign(1.0, way); };
    const std::array ends{std::pair{control.least, next(control.least, -HUGE_VAL)}, std::pair{control.most, next(control.most, HUGE_VAL)}};
    auto values = ends | std::views::filter([](const auto& end) { return std::isfinite(end.first) && std::isfinite(end.second); }) | std::views::values | std::ranges::to<std::vector>();
    values.append_range(real ? std::vector{std::nan("")} : std::vector<double>{});
    return values;
}

// --- [DESIGNS]

struct Subject {
    std::string_view preset;
    std::unique_ptr<material_design, std::constant_wrapper<material_design_destroy>> design;
    std::string place;
    std::vector<Control> controls;
};

auto subjects(const material_stage& stage) -> std::vector<Subject> {
    const auto& ground = *std::ranges::find_if(stages(), [](const material_stage& held) { return held.role == material_role_substance && held.preset_count > 0U && held.presets->field_count == 0U; });
    const auto made = [&](const material_preset& preset) {
        auto own = *preset.node;
        const bool joins = stage.role == material_role_join;
        own.before = joins ? 1U : 0U;
        own.second = joins ? 2U : 0U;
        std::vector nodes{own};
        nodes.insert(nodes.begin(), joins ? 2U : 0U, *ground.presets->node);
        const material_graph graph{.nodes = nodes.data(), .count = nodes.size(), .fields = preset.fields, .field_count = preset.field_count};
        material_design* design{};
        const auto answer = answered([&](const material_error** error) { return material_design_create(&library(), &graph, &design, error); });
        INFO(std::format("{} {}: {} {}", stage.name, preset.name, answer.place, answer.message));
        REQUIRE(answer.status == material_status_done);
        const auto& read = *material_design_graph_read(design);
        const auto& node = read.nodes[read.count - 1U];
        return Subject{.preset = preset.name, .design{design}, .place = node.place, .controls = controls_of(stage, static_cast<const std::byte*>(node.record))};
    };
    return std::span{stage.presets, stage.preset_count} | std::views::transform(made) | std::ranges::to<std::vector>();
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

// --- [VERDICTS]

auto outliers(const material_measure& measure) -> std::vector<Outlier> {
    constexpr double half_step = 0x1p-11;
    constexpr auto lanes = sizeof(material_texel) / sizeof(float);
    const std::array seen{std::bit_cast<std::array<float, lanes>>(measure.least), std::bit_cast<std::array<float, lanes>>(measure.most)};
    const auto stored = [](const material_channel& channel) { return channel.property + channel.lanes <= lanes; };
    const auto worst = [&](const material_channel& channel) {
        const auto held =
            seen | std::views::transform([&](const auto& texel) { return std::span{texel}.subspan(channel.property, channel.lanes); }) | std::views::join | std::views::transform([&](float value) {
                return Outlier{.property = channel.name, .value = static_cast<double>(value), .least = static_cast<double>(channel.least), .most = static_cast<double>(channel.most)};
            });
        return std::ranges::max(held | std::ranges::to<std::vector>(), {}, &Outlier::excess);
    };
    return channels() | std::views::filter(stored) | std::views::transform(worst) | std::views::filter([](const Outlier& found) {
        return found.excess() > half_step * std::max(std::abs(found.least), std::abs(found.most));
    }) | std::ranges::to<std::vector>();
}

auto formed(const material_design& design, const Site& site) -> std::vector<Outlier> {
    constexpr std::uint32_t side = 4U;
    constexpr scheduling_pace alone{.share = 0.001F};
    material_program* program{};
    const auto compiled = answered([&](const material_error** error) { return material_design_compile(&design, nullptr, 0U, nullptr, &program, error); });
    const std::unique_ptr<material_program, std::constant_wrapper<material_program_destroy>> kept{program};
    INFO(compiled.message);
    REQUIRE(compiled.status == material_status_done);
    const material_domain domain{.placement = {.origin = site.at, .texel = site.texel}, .width = side, .height = side, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp};
    material_bake* bake{};
    const auto created = answered([&](const material_error** error) { return material_bake_create(program, nullptr, &domain, nullptr, 0.0F, alone, &bake, error); });
    const std::unique_ptr<material_bake, std::constant_wrapper<material_bake_destroy>> held{bake};
    INFO(created.message);
    REQUIRE(created.status == material_status_done);
    material_measure measure{};
    const auto measured = answered([&](const material_error** error) { return material_bake_measure(bake, 0U, 0U, nullptr, nullptr, &measure, error); });
    INFO(measured.message);
    REQUIRE(measured.status == material_status_done);
    return outliers(measure);
}

struct Faults {
    std::string_view stage;
    std::map<std::pair<std::string, std::string_view>, Fault> found{};

    auto judge(const Subject& subject, const std::string& change, const material_design& design, const Site& site, const std::set<std::string_view>& own = {}) -> std::set<std::string_view> {
        INFO(std::format("{} {} with {} at {}", stage, subject.preset, change, site.name));
        const auto beyond = formed(design, site) | std::views::filter([&](const Outlier& outlier) { return !own.contains(outlier.property); }) | std::ranges::to<std::vector>();
        std::ranges::for_each(beyond, [&](const Outlier& outlier) {
            auto& fault = found[{change, outlier.property}];
            const bool worse = fault.presets.empty() || outlier.excess() > fault.excess;
            fault.worst = worse ? std::format("{} is {}, outside {} to {}", outlier.property, outlier.value, outlier.least, outlier.most) : fault.worst;
            fault.excess = worse ? outlier.excess() : fault.excess;
            fault.presets.insert(subject.preset);
        });
        return beyond | std::views::transform(&Outlier::property) | std::ranges::to<std::set>();
    }

    auto judge(const Subject& subject) -> std::set<std::string_view> {
        return std::ranges::fold_left(sites, std::set<std::string_view>{}, [&](std::set<std::string_view> own, const Site& site) {
            own.insert_range(judge(subject, "nothing changed", *subject.design, site));
            return own;
        });
    }

    auto report() const -> void {
        std::ranges::for_each(found, [&](const auto& entry) {
            const auto& [key, fault] = entry;
            UNSCOPED_INFO(std::format("{} with {}: {}, in {} presets, {} the first", stage, key.first, fault.worst, fault.presets.size(), *fault.presets.begin()));
        });
        CHECK(found.empty());
    }
};

}

// --- [LAWS] ----------------------------------------------------------------------------

auto limits::expect_bounded_at_limits(std::string_view stage) -> void {
    Faults faults{.stage = stage};
    std::ranges::for_each(std::views::enumerate(subjects(stage_named(stage))), [&](const auto& row) {
        const auto& [at, subject] = row;
        const auto own = faults.judge(subject);
        std::ranges::for_each(std::views::enumerate(subject.controls), [&](const auto& entry) {
            const auto& [index, control] = entry;
            std::ranges::for_each(std::array{control.least, control.most} | std::views::filter([](double value) { return std::isfinite(value); }), [&](double value) {
                const auto change = std::format("{} = {}", control.path, value);
                const auto [design, answer] = with(subject, control, value);
                const bool elsewhere = answer.refusal == material_refusal_outside && !answer.place.ends_with(control.path);
                INFO(std::format("{} {} with {}: {}", stage, subject.preset, change, answer.message));
                CHECK((answer.status == material_status_done || elsewhere));
                std::ranges::for_each(std::span{design.get(), design != nullptr ? 1UZ : 0UZ},
                    [&](const material_design& made) { faults.judge(subject, change, made, sites[static_cast<std::size_t>(at + index) % sites.size()], own); });
            });
        });
    });
    faults.report();
}

auto limits::expect_refused_past_limits(std::string_view stage) -> void {
    const auto made = subjects(stage_named(stage));
    std::ranges::for_each(made | std::views::take(1U), [&](const Subject& subject) {
        std::ranges::for_each(subject.controls, [&](const Control& control) {
            std::ranges::for_each(past(control), [&](double value) {
                const auto [design, answer] = with(subject, control, value);
                INFO(std::format("{} {} with {} = {}, limits {} to {}: {}", stage, subject.preset, control.path, value, control.least, control.most, answer.message));
                CHECK(design == nullptr);
                CHECK(answer.refusal != material_refusal_none);
            });
        });
    });
    SUCCEED();
}

auto limits::expect_bounded_behind_fields(std::string_view stage) -> void {
    Faults faults{.stage = stage};
    const auto made = subjects(stage_named(stage));
    std::ranges::for_each(made | std::views::take(1U), [&](const Subject& subject) {
        const auto own = faults.judge(subject);
        std::ranges::for_each(subject.controls, [&](const Control& control) {
            std::ranges::for_each(far, [&](double value) {
                const auto [design, answer] = led(subject, control, value);
                std::ranges::for_each(std::span{design.get(), design != nullptr ? 1UZ : 0UZ},
                    [&](const material_design& follows) { faults.judge(subject, std::format("{} following a field of {}", control.path, value), follows, sites.front(), own); });
            });
        });
    });
    faults.report();
}
