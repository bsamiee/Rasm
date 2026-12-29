#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <flat_set>
#include <format>
#include <functional>
#include <initializer_list>
#include <map>
#include <memory>
#include <optional>
#include <ranges>
#include <set>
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
using material::compiled;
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

struct Rows {
    const std::byte* first;
    std::uint32_t count;
};

struct Subject {
    std::string_view look;
    std::unique_ptr<material_design, std::constant_wrapper<material_design_destroy>> design;
    std::string_view place;
    std::vector<Control> controls;
};

struct Changed {
    std::unique_ptr<material_design, std::constant_wrapper<material_design_destroy>> design;
    Answer answer;
};

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array sites{
    material_placement{.texel = 1e-4F}, material_placement{.origin = {.x = 0.137F, .y = 0.731F}, .texel = 1e-3F}, material_placement{.origin = {.x = -41.7F, .y = 28.3F}, .texel = 1.0F}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [INTERFACE]

template <typename Item>
auto listed(std::size_t (*read)(const material_library*, const Item**)) -> std::span<const Item> {
    const Item* first{};
    const auto count = read(&library(), &first);
    return data::outcomes::borrowed(first, count);
}

auto stage_named(std::string_view name) -> const material_stage& { return *std::ranges::find(listed(material_library_stages_read), name, &material_stage::name); }

// --- [CONTROLS]

auto ends(std::ranges::sized_range auto values) {
    const auto stride = std::max(1Z, std::ranges::ssize(values) - 1);
    return std::move(values) | std::views::stride(stride);
}

auto controls_of(const material_stage& record, std::span<const std::byte> held, const std::string& prefix = {}, std::string_view wanted = {}) -> std::vector<Control> {
    const auto controls_in = [&](const material_parameter& parameter) -> std::vector<Control> {
        const auto place = held.subspan(parameter.offset);
        const auto count = std::max(parameter.count, 1U);
        const auto indexed = parameter.count != 0U || parameter.kind == material_parameter_kind_rows;
        const auto name = [&](std::size_t index) { return indexed ? std::format("{}{}[{}]", prefix, parameter.name, index) : prefix + parameter.name; };
        const auto inside = [&](const Rows& rows) {
            const auto nested = [&](const material_stage& part) {
                const auto entries = data::outcomes::borrowed(rows.first, std::size_t{rows.count} * part.size);
                const auto used = [&] {
                    const auto last = std::ranges::find_last_if(entries, [](std::byte value) static { return value != std::byte{}; });
                    return last.empty() ? 0UZ : 1UZ + static_cast<std::size_t>(last.begin() - entries.begin()) / part.size;
                };
                const auto size = parameter.kind == material_parameter_kind_part && indexed ? used() : std::size_t{rows.count};
                return ends(std::views::indices(size))
                       | std::views::transform([&](std::size_t index) { return controls_of(part, entries.subspan(index * part.size, part.size), name(index) + ".", wanted); })
                       | std::views::join
                       | std::ranges::to<std::vector>();
            };
            return data::outcomes::borrowed(parameter.part).transform([&](const char& first) { return nested(stage_named(&first)); }).value_or(std::vector<Control>{});
        };
        switch (parameter.kind) {
        case material_parameter_kind_number:
        case material_parameter_kind_color:
        case material_parameter_kind_choice: {
            const auto size = parameter_scalar_size(parameter.scalar) * parameter.lanes;
            return std::views::indices(std::size_t{count})
                   | std::views::transform([&](std::size_t index) { return Control{.path = name(index), .parameter = &parameter, .bytes = place.subspan(index * size, size)}; })
                   | std::ranges::to<std::vector>();
        }
        case material_parameter_kind_part:
            return inside({.first = place.data(), .count = count});
        case material_parameter_kind_rows: {
            std::array<std::byte, sizeof(Rows)> bytes{};
            std::ranges::copy(place.first(bytes.size()), bytes.begin());
            return inside(std::bit_cast<Rows>(bytes));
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
    const auto included = [&](const material_parameter& parameter) {
        return (parameter.flags & material_parameter_flags_supplied) == 0U && (wanted.empty() || (wanted.starts_with(prefix) && wanted.substr(prefix.size()).starts_with(parameter.name)));
    };
    return data::outcomes::borrowed(record.parameters, record.parameter_count) | std::views::filter(included) | std::views::transform(controls_in) | std::views::join | std::ranges::to<std::vector>();
}

auto settings(const material_parameter& parameter) -> std::flat_set<double> {
    const bool shared = (parameter.flags & material_parameter_flags_share) != 0U;
    const std::array numbers{parameter.least, parameter.usual_least, parameter.usual_most, shared ? 1.0 : parameter.most};
    const auto choices = data::outcomes::borrowed(parameter.cases, parameter.case_count) | std::views::transform(&material_case::value);
    const bool flags = (parameter.flags & material_parameter_flags_combined) != 0U;
    const auto mask = static_cast<std::uint32_t>(std::ranges::fold_left(choices, std::int64_t{}, std::bit_or{}));
    const auto limit = [&](double value) { return choices.empty() && std::isfinite(value); };
    const auto cases = choices | std::views::transform([](std::int64_t value) static { return static_cast<double>(value); });
    return std::views::concat(numbers | std::views::filter(limit), cases, std::array{0.0, static_cast<double>(mask)} | std::views::take(flags ? 2 : 0)) | std::ranges::to<std::flat_set<double>>();
}

auto past(const material_parameter& parameter) -> std::vector<double> {
    const bool real = parameter.scalar == parameter_scalar_float32;
    const auto [least, most] = parameter.case_count > 0U ? std::ranges::minmax(settings(parameter)) : std::ranges::minmax_result<double>{.min = parameter.least, .max = parameter.most};
    const auto next = [real](double at, double way) { return real ? static_cast<double>(std::nextafter(static_cast<float>(at), static_cast<float>(way))) : at + std::copysign(1.0, way); };
    auto values = std::array{std::pair{least, -HUGE_VAL}, std::pair{most, HUGE_VAL}}
                  | std::views::filter([](const auto& end) static { return std::isfinite(end.first); })
                  | std::views::transform([&](const auto& end) { return next(end.first, end.second); })
                  | std::ranges::to<std::vector>();
    values.append_range(real ? std::vector{std::nan("")} : std::vector<double>{});
    return values;
}

// --- [DESIGNS]

auto place_of(const material_node& node [[clang::lifetimebound]]) -> std::string_view {
    return data::outcomes::borrowed(node.place).transform([](const char& first [[clang::lifetimebound]]) static { return std::string_view{&first}; }).value_or(node.stage);
}

auto subject_of(std::string_view look, std::unique_ptr<material_design, std::constant_wrapper<material_design_destroy>> design, const material_node& node) -> Subject {
    return {
        .look = look,
        .design = std::move(design),
        .place = place_of(node),
        .controls = controls_of(stage_named(node.stage), data::outcomes::borrowed(static_cast<const std::byte*>(node.record), node.size))
    };
}

auto look_of(const material_stage& stage, std::size_t index = 0U) -> Subject {
    const auto preset = stage.preset_count > 0U ? std::string_view{data::outcomes::borrowed(stage.presets, stage.preset_count)[index].name} : std::string_view{};
    const auto laid = [](const material_stage& held, std::string_view look, std::string_view input) static { return std::format(R"({{"stage": "{}", "base": "{}"{}}})", held.name, look, input); };
    const auto joined = [&] {
        const auto plain = [](const material_stage& held) static { return held.role == material_role_substance && held.preset_count > 0U && held.presets->field_count == 0U; };
        const auto& ground = *std::ranges::find_if(listed(material_library_stages_read), plain);
        const auto below = laid(ground, ground.presets->name, {});
        return std::format("{}, {}", below, laid(stage, preset, std::format(R"(, "with": {})", below)));
    };
    const auto steps = stage.role == material_role_join ? joined() : laid(stage, preset, {});
    CAPTURE(stage.name, preset);
    auto design = design_of(std::format(R"({{"formed": [{}]}})", steps));
    const auto& read = *material_design_graph_read(design.get());
    return subject_of(preset, std::move(design), data::outcomes::borrowed(read.nodes, read.count).back());
}

auto looks(const material_stage& stage) {
    return std::views::indices(std::max(stage.preset_count, 1UZ)) | std::views::transform([&stage](std::size_t index) { return look_of(stage, index); });
}

auto laid_in(const material_stage& stage, const material_chain& chain) -> std::optional<Subject> {
    auto design = design_of(chain.text);
    const auto& graph = *material_design_graph_read(design.get());
    const auto nodes = data::outcomes::borrowed(graph.nodes, graph.count);
    const auto node = std::ranges::find(nodes, std::string_view{stage.name}, &material_node::stage);
    return graph.image_count == 0U && node != nodes.end() ? std::optional{subject_of(chain.name, std::move(design), *node)} : std::nullopt;
}

auto edited(const Subject& subject, const Control& control, material_edit edit) -> Changed {
    const auto place = std::format("{}.{}", subject.place, control.path);
    edit.place = place.c_str();
    Changed changed{};
    changed.answer = answered([&](void** error) { return material_design_edit(subject.design.get(), &edit, 1U, std::out_ptr(changed.design), error); });
    return changed;
}

auto with(const Subject& subject, const Control& control, double value) -> Changed {
    const std::vector lanes(control.parameter->lanes, value);
    return edited(subject, control, {.value = lanes.data(), .count = lanes.size(), .kind = material_edit_kind_lanes});
}

// --- [SURFACES]

auto measured(material_program& program, const material_placement& site, std::uint32_t side) {
    constexpr scheduling_pace alone{.share = 0.001F};
    const auto center = [&](std::uint32_t index) { return (static_cast<float>(index) + 0.5F) * site.texel; };
    const auto sample = [&](std::uint32_t index) { return packed_float4{site.origin.x + center(index % side), site.origin.y + center(index / side), site.origin.z, 1.0F}; };
    const bool fields = material_program_graph_read(&program)->field_count > 0U;
    auto positions = std::views::indices(fields ? side * side : 0U) | std::views::transform(sample) | std::ranges::to<std::vector>();
    shading_texture_memory points{.first = positions.data(), .width = side, .height = side, .lanes = 4U, .scalar = shading_texture_scalar_float32};
    const material_domain domain{.placement = site, .positions = fields ? &points : nullptr, .width = side, .height = side, .across = shading_texture_wrap_clamp, .down = shading_texture_wrap_clamp};
    const auto bake = made_by<material_bake, material_bake_destroy>(material_bake_create, &program, nullptr, &domain, nullptr, 0.0F, alone);
    material_measure measure{};
    finished([&](void** error) { return material_bake_measure(bake.get(), 0U, 0U, nullptr, nullptr, &measure, error); });
    return std::bit_cast<std::array<std::array<float, sizeof(material_texel) / sizeof(float)>, 2>>(std::array{measure.least, measure.most});
}

auto outside(material_program& program, const material_placement& site) -> std::string {
    const auto bounds = measured(program, site, 4U);
    const auto told = [&](const material_channel& channel) {
        const auto size = [](float bound) static { return std::isfinite(bound) ? std::abs(bound) : 0.0F; };
        const float half_step = 0x1p-11F * std::max(size(channel.least), size(channel.most));
        const auto values =
            std::views::indices(bounds.size() * channel.lanes) | std::views::transform([&](std::size_t at) { return bounds[at % bounds.size()][channel.property + at / bounds.size()]; });
        const auto found = std::ranges::find_if_not(values, [&](float value) { return std::isfinite(value) && value >= channel.least - half_step && value <= channel.most + half_step; });
        return found == values.end() ? std::string{} : std::format("{} is {}, outside {} to {}; ", channel.name, *found, channel.least, channel.most);
    };
    return listed(material_library_channels_read)
           | std::views::filter([&](const material_channel& channel) { return channel.property + channel.lanes <= bounds.front().size(); })
           | std::views::transform(told)
           | std::views::join
           | std::ranges::to<std::string>();
}

auto expect_bounded(const Changed& changed, const material_placement& site) -> void {
    CAPTURE(site.texel, changed.answer.message);
    CHECK((changed.design != nullptr ? outside(*compiled(*changed.design), site) : std::string{}) == "");
}

}

// --- [LAWS]

auto limits::expect_bounded_at_limits(std::string_view stage) -> void {
    std::set<std::string> exercised;
    std::ranges::for_each(std::views::enumerate(looks(stage_named(stage))), [&](const auto& row) {
        const auto& [at, subject] = row;
        CAPTURE(subject.look);
        const auto program = compiled(*subject.design);
        std::ranges::for_each(sites, [&](const material_placement& site) {
            CAPTURE(site.texel);
            CHECK(outside(*program, site) == "");
        });
        const auto unseen = [&](const Control& control) { return !exercised.contains(control.path); };
        std::ranges::for_each(std::views::enumerate(subject.controls | std::views::filter(unseen)), [&](const auto& entry) {
            const auto& [index, control] = entry;
            exercised.insert(control.path);
            std::ranges::for_each(ends(settings(*control.parameter)), [&](double value) {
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
            const auto text = std::format(R"({{"field": {{"stage": "field_value", "value": {}}}}})", value);
            expect_bounded(edited(subject, control, {.value = text.data(), .count = text.size(), .kind = material_edit_kind_text}), sites.front());
        });
    });
    SUCCEED();
}

auto limits::expect_controls_shown(std::string_view stage, std::initializer_list<std::string_view> chains) -> void {
    constexpr std::uint32_t side = 8U;
    const auto& record = stage_named(stage);

    std::map<std::string, bool> shown;
    bool visible{};
    const auto look = [&](const Subject& subject, std::uint32_t extent) {
        const std::array views{material_placement{.texel = record.width / static_cast<float>(extent)}, sites[1], sites[0], material_placement{.texel = sites[1].texel}};
        std::optional<decltype(compiled(*subject.design))> original;
        std::array<std::optional<decltype(measured(**original, views.front(), extent))>, views.size()> baseline{};
        const auto observe = [&](material_program& program) {
            std::ranges::for_each(std::views::indices(views.size()) | std::views::take_while([&](std::size_t) { return !visible; }), [&](std::size_t index) {
                auto& still = baseline[index];
                const auto before = [&] -> const auto& {
                    const auto& program_before = original ? *original : original.emplace(compiled(*subject.design));
                    return still.emplace(measured(*program_before, views[index], extent));
                };
                visible = measured(program, views[index], extent) != (still ? *still : before());
            });
        };
        std::ranges::for_each(subject.controls, [&](const Control& control) {
            const auto field = [](auto part) static {
                const std::string_view name{part};
                return name.substr(0U, name.find('['));
            };
            auto& observed = shown[control.path | std::views::split(']') | std::views::transform(field) | std::views::join_with(std::string_view{"[]"}) | std::ranges::to<std::string>()];
            const auto readable = [&](const material_program& program) {
                const auto& graph = *material_program_graph_read(&program);
                const auto same = [&](const material_node& node) { return stage == node.stage && subject.place == place_of(node); };
                return std::ranges::any_of(data::outcomes::borrowed(graph.nodes, graph.count) | std::views::filter(same), [&](const material_node& node) {
                    const auto controls = controls_of(record, data::outcomes::borrowed(static_cast<const std::byte*>(node.record), node.size), {}, control.path);
                    const auto own = std::ranges::find(controls, control.path, &Control::path);
                    return own != controls.end() && !std::ranges::equal(own->bytes, control.bytes);
                });
            };
            const auto needed = [&](double) { return !observed || !visible; };
            const auto change = [&](double value) {
                const auto changed = with(subject, control, value);
                const auto program = data::outcomes::borrowed(changed.design.get()).transform(compiled);
                std::ranges::for_each(program, [&](const auto& made) {
                    observed = observed || readable(*made);
                    observe(*made);
                });
            };
            const auto& parameter = *control.parameter;
            const auto values = settings(parameter);
            const auto interior = [&](double value) { return parameter.case_count == 0U && values.size() < 2U && parameter.least < value && value < parameter.most && !values.contains(value); };
            std::ranges::for_each(std::views::concat(values, std::array{0.0, 1.0, -1.0} | std::views::filter(interior)) | std::views::take_while(needed), change);
        });
    };
    const auto subjects = looks(record) | std::ranges::to<std::vector>();
    const auto preview = [&](const Subject& subject) { look(subject, side); };
    std::ranges::for_each(subjects, preview);
    const auto shipped = listed(material_library_chains_read);
    const auto needed = [&](const auto&) { return !visible || std::ranges::contains(shown | std::views::values, false); };
    std::ranges::for_each(chains | std::views::take_while(needed), [&](std::string_view name) {
        const auto chain = std::ranges::find(shipped, name, &material_chain::name);
        std::ranges::for_each(laid_in(record, *chain), preview);
    });
    std::ranges::for_each(subjects | std::views::take_while(needed), [&](const Subject& subject) { look(subject, 4U * side); });
    std::ranges::for_each(shown, [](const auto& control) static {
        const auto& [path, observed] = control;
        CAPTURE(path);
        CHECK(observed);
    });
    CHECK((shown.empty() || visible));
}
