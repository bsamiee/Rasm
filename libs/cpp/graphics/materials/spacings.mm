#include "spacings.h"

#import <Metal/MTLBuffer.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <compare>
#include <cstddef>
#include <cstdint>
#include <deque>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "catalog.hxx"
#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "data/outcomes/traversal.hxx"
#include "following.hxx"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/queue.hxx"
#include "graphics/shading/fields/repeats.h"
#include "library.hxx"
#include "records.hxx"
#include "stage.h"

using data::outcomes::each;
using graphics::scheduling::contain;
using graphics::scheduling::Failure;

#pragma clang assume_nonnull begin

namespace graphics::materials {
namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Nudged_number {
    std::string place;
    const material_parameter* parameter;
    Address at;
    float stated;
    float nudged;
};

struct Pattern_record {
    std::string kernel;
    std::string place;
    std::size_t node;
    Address at;
    std::vector<Nudged_number> numbers;

    auto variants() const -> std::size_t { return numbers.size() + 1U; }

    auto written(Record_bytes made, std::size_t variant) const -> Record_bytes;
};

struct Spacing_rows {
    std::vector<Pattern_record> records{};
    std::deque<std::vector<material_spacing_control>> controls{};
    std::vector<material_spacing> rows{};
};

enum class Side : std::uint8_t { across, down };

struct Offset {
    double ahead;
    double aside;
};

struct Closing {
    shading_pattern_turned lines;
    std::optional<double> straight;
    double finest;
};

struct Solved {
    double value;
    float change;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LINES]

auto turned(const shading_pattern_steps& steps) -> shading_pattern_turned { return shading_pattern_steps_turned(steps, std::cos(steps.angle), std::sin(steps.angle)); }

auto fitted(const shading_pattern_steps& steps, const material_tile& tile, float stretch) -> shading_pattern_fit { return shading_pattern_fitted(turned(steps), tile.width, tile.height, stretch); }

auto offset(const packed_float2& step, Side side) -> Offset {
    return side == Side::across ? Offset{.ahead = double{step.x}, .aside = double{step.y}} : Offset{.ahead = double{step.y}, .aside = double{step.x}};
}

auto straight_distance(const shading_pattern_turned& lines, Side side) -> std::optional<double> {
    constexpr auto rows = 64UZ;
    constexpr double plumb = 0x1p-16;
    const auto [ahead, aside] = offset(lines.along, side);
    const auto level = [](double lean, double reach) static { return std::abs(lean) <= plumb * std::abs(reach); };
    const auto crossed = [&] {
        const auto up = offset(lines.up, side);
        const auto row = [&](std::size_t index) {
            const auto times = static_cast<double>(index + 1U);
            const auto count = std::rint(-times * up.aside / aside);
            const auto reach = count * ahead + times * up.ahead;
            return level(count * aside + times * up.aside, reach) ? std::optional{std::abs(reach)} : std::nullopt;
        };
        auto found = std::views::indices(rows) | std::views::transform(row) | std::views::join;
        return level(aside, ahead) ? std::optional{std::abs(ahead)} : std::optional<double>{data::outcomes::borrowed(found.begin(), found.end())};
    };
    return shading_pattern_is_crossed(lines) ? crossed() : std::optional{level(ahead, aside) ? 0.0 : (ahead * ahead + aside * aside) / std::abs(ahead)};
}

// --- [SIZES]

template <typename Step>
auto settled(double from, std::size_t most, Step step) -> std::optional<double> {
    auto held = std::optional{from};
    auto next = std::invoke(step, from);
    for (auto left = most; left > 0U && next && std::is_neq(*next <=> *held); --left) {
        held = next;
        next = std::invoke(step, *held);
    }
    return next && std::is_eq(*next <=> *held) ? next : std::nullopt;
}

auto closed_from(const Closing& pattern, Side side, double from, float stretch, bool longer) -> std::optional<double> {
    constexpr auto places = 256UZ;
    const auto closes = [&](double length) {
        const auto extent = static_cast<float>(length);
        return length > 0.0 && (longer ? length >= from : length <= from)
               && shading_pattern_fitted(pattern.lines, side == Side::across ? extent : 0.0F, side == Side::down ? extent : 0.0F, stretch).closes != 0U;
    };
    const auto first = [&](auto lengths) -> std::optional<double> { return data::outcomes::find(lengths, closes); };
    const auto counted = [&](double distance) {
        const auto toward = longer ? 1.0 : -1.0;
        const auto edge = 1.0 - toward * std::min(double{stretch}, 0.5);
        const auto multiples = [&](double times) {
            return first(std::array{from, times * distance * edge, times * distance, (times + toward) * distance * edge, (times + toward) * distance, (times + 2.0 * toward) * distance});
        };
        return distance > 0.0 ? multiples(longer ? std::floor(from / distance) : std::ceil(from / distance)) : std::optional{from};
    };
    const auto scanned = [&] {
        const auto place = [&](std::size_t index) { return from + static_cast<double>(index) * (longer ? pattern.finest : -pattern.finest); };
        return first(std::views::indices(places) | std::views::transform(place));
    };
    return pattern.straight ? counted(*pattern.straight) : scanned();
}

auto sizes_near(std::span<const shading_pattern_steps> stated, Side side, float from, float stretch) -> material_tile_sizes {
    constexpr auto turns = 4096UZ;
    constexpr double farthest = 64.0;
    const auto closing = [&](const shading_pattern_steps& steps) {
        const auto lines = turned(steps);
        const auto along = std::hypot(double{lines.along.x}, double{lines.along.y});
        const auto up = shading_pattern_is_crossed(lines) ? std::hypot(double{lines.up.x}, double{lines.up.y}) : along;
        return Closing{.lines = lines, .straight = straight_distance(lines, side), .finest = 0.125 * std::min(along, up)};
    };
    const auto patterns = stated | std::views::transform(closing) | std::ranges::to<std::vector>();
    const auto nearest = [&](bool longer) {
        const auto stepped = [&](double length) {
            return std::ranges::fold_left(patterns, std::optional{length}, [&](std::optional<double> held, const Closing& pattern) {
                return held.and_then([&](double at) { return at <= farthest * double{from} ? closed_from(pattern, side, at, stretch, longer) : std::nullopt; });
            });
        };
        return from > 0.0F ? static_cast<float>(settled(double{from}, turns, stepped).value_or(0.0)) : 0.0F;
    };
    return {.shorter = nearest(false), .longer = nearest(true)};
}

// --- [CONTROLS]

auto moved(const shading_pattern_steps& steps, const shading_pattern_steps& rate, double by) -> shading_pattern_steps {
    const auto at = [by](float held, float change) { return static_cast<float>(std::fma(double{change}, by, double{held})); };
    return {.along = {at(steps.along.x, rate.along.x), at(steps.along.y, rate.along.y)}, .up = {at(steps.up.x, rate.up.x), at(steps.up.y, rate.up.y)}, .angle = at(steps.angle, rate.angle)};
}

auto missed(const shading_pattern_steps& steps, const shading_pattern_fit& fit, const material_tile& tile) -> std::array<double, 4U> {
    const auto lines = turned(steps);
    const auto across = shading_pattern_reached(lines, tile.width, 0.0F, fit.across.along, fit.across.up);
    const auto down = shading_pattern_reached(lines, 0.0F, tile.height, fit.down.along, fit.down.up);
    const auto left = [&](shading_pattern_side_flags side, double length, double reached) { return (fit.closes & side) != 0U ? length * reached : 0.0; };
    return {
        left(shading_pattern_side_flags_across, double{tile.width}, double{across.x} - 1.0),
        left(shading_pattern_side_flags_across, double{tile.width}, double{across.y}),
        left(shading_pattern_side_flags_down, double{tile.height}, double{down.x}),
        left(shading_pattern_side_flags_down, double{tile.height}, double{down.y} - 1.0)
    };
}

auto solved(const shading_pattern_steps& steps, const material_spacing_number& number, const material_tile& tile) -> Solved {
    constexpr auto rounds = 8UZ;
    const auto stated = double{number.value};
    const auto change_at = [&](double value) { return fitted(moved(steps, number.rate, value - stated), tile, 1.0F).change; };
    const auto step = [&](const Solved& held) {
        const auto by = held.value - stated;
        const auto nudge = std::max(std::abs(held.value), 0x1p-10) * 0x1p-8;
        const auto fit = fitted(moved(steps, number.rate, by), tile, 1.0F);
        const auto here = missed(moved(steps, number.rate, by), fit, tile);
        const auto beside = missed(moved(steps, number.rate, by + nudge), fit, tile);
        const auto rates = std::views::zip_transform([nudge](double next, double now) { return (next - now) / nudge; }, beside, here) | std::ranges::to<std::vector>();
        const auto sum = [](const auto& one, const auto& other) static { return std::ranges::fold_left(std::views::zip_transform(std::multiplies{}, one, other), 0.0, std::plus{}); };
        const auto square = sum(rates, rates);
        const auto value = std::clamp(square > 0.0 ? held.value - sum(here, rates) / square : held.value, double{number.least}, double{number.most});
        return Solved{.value = value, .change = change_at(value)};
    };

    struct Search {
        Solved at;
        Solved best;
    };

    const auto start = Solved{.value = stated, .change = change_at(stated)};
    const auto closer = [&](const Search& held, std::size_t) {
        const auto next = step(held.at);
        return Search{.at = next, .best = next.change < held.best.change ? next : held.best};
    };
    const auto exact = std::ranges::fold_left(std::views::indices(rounds), Search{.at = start, .best = start}, closer).best;
    const auto rounded = [&](int digits) {
        const auto scale = std::pow(10.0, digits - 1.0 - std::floor(std::log10(std::abs(exact.value))));
        const auto value = std::rint(exact.value * scale) / scale;
        return Solved{.value = value, .change = change_at(value)};
    };
    const auto serves = [&](const Solved& held) {
        return held.value >= double{number.least} && held.value <= double{number.most} && held.change <= std::max(exact.change, shading_pattern_most_change(0.0F));
    };
    const auto plain = std::views::iota(2, std::numeric_limits<float>::max_digits10 + 1) | std::views::transform(rounded);
    const auto found = std::ranges::find_if(plain, serves);
    return found != plain.end() ? *found : exact;
}

// --- [RECORDS]

auto numbers_of(const Part& part, const Record_bytes& record) -> std::vector<Nudged_number> {
    const auto moves = [](const material_parameter& parameter) static {
        return parameter.kind == material_parameter_kind_number && parameter.scalar == parameter_scalar_float32 && (parameter.unit == parameter_unit_meter || parameter.unit == parameter_unit_radian);
    };
    const auto lanes_at = [&](const material_parameter& parameter, std::uint32_t entry) {
        const Address first{.list = part.at.list, .offset = part.at.offset + parameter.offset + std::size_t{entry} * parameter.lanes * sizeof(float)};
        const auto place_of = [&](std::uint32_t lane) { return Address{.list = first.list, .offset = first.offset + lane * sizeof(float)}; };
        const auto name = joined(part.place, parameter.name);
        const auto own = parameter.count > 0U ? indexed(name, entry) : name;
        return std::views::indices(parameter.lanes) | std::views::transform([&](std::uint32_t lane) {
            const auto stated = got<float>(record.at(place_of(lane)));
            const auto by = std::max(std::abs(stated), 0x1p-10F) * 0x1p-6F;
            return Nudged_number{
                .place = parameter.lanes > 1U ? indexed(own, lane) : own,
                .parameter = &parameter,
                .at = place_of(lane),
                .stated = stated,
                .nudged = double{stated} + double{by} <= parameter.most ? stated + by : stated - by
            };
        }) | std::ranges::to<std::vector>();
    };
    std::vector<Nudged_number> numbers{};
    std::ranges::for_each(part.definition->parameters | std::views::filter(moves), [&](const material_parameter& parameter) {
        std::ranges::for_each(std::views::indices(std::max(parameter.count, 1U)), [&](std::uint32_t entry) { numbers.append_range(lanes_at(parameter, entry)); });
    });
    return numbers;
}

auto rate_of(const shading_pattern_steps& stated, const shading_pattern_steps& moved, double by) -> shading_pattern_steps {
    const auto at = [by](float from, float to) { return static_cast<float>((double{to} - double{from}) / by); };
    return {.along = {at(stated.along.x, moved.along.x), at(stated.along.y, moved.along.y)}, .up = {at(stated.up.x, moved.up.x), at(stated.up.y, moved.up.y)}, .angle = at(stated.angle, moved.angle)};
}

// --- [RECORDS]

auto Pattern_record::written(Record_bytes made, std::size_t variant) const -> Record_bytes {
    const auto taken = std::min(variant, 1UZ);
    std::ranges::for_each(numbers | std::views::drop(variant - taken) | std::views::take(taken), [&](const Nudged_number& number) { put(made.at(number.at), number.nudged); });
    return made;
}

auto pattern_records(const Graph& graph, const Catalog& catalog, const std::function<bool(std::string_view)>& published) -> std::vector<Pattern_record> {
    std::vector<Pattern_record> records{};
    std::ranges::for_each(std::views::enumerate(graph.nodes), [&](const auto& entry) {
        const auto& [index, node] = entry;
        const auto& bytes = node.made;
        const auto stated = catalog.record(node.stage).transform([&](const Definition& stage) { return parts_of(stage, bytes, {}, node.place); }).value_or(std::vector<Part>{});
        const auto kernel_of = [](const Part& part) static { return part.definition->name + "_spacings"; };
        std::ranges::for_each(stated | std::views::filter([&](const Part& part) { return std::invoke(published, kernel_of(part)); }), [&](const Part& part) {
            auto numbers = parts_of(*part.definition, bytes, part.at, part.place) | std::views::transform([&](const Part& inner) { return numbers_of(inner, bytes); }) | std::views::join;
            records.push_back({.kernel = kernel_of(part), .place = part.place, .node = static_cast<std::size_t>(index), .at = part.at, .numbers = numbers | std::ranges::to<std::vector>()});
        });
    });
    return records;
}

auto spacing_rows(std::vector<Pattern_record> records, std::span<const std::span<const shading_pattern_steps>> measured) -> Spacing_rows {
    constexpr std::size_t stride = material_stated_steps_limit;
    Spacing_rows made{.records = std::move(records)};
    std::ranges::for_each(std::views::zip(made.records, measured), [&](const auto& pair) {
        const auto& [record, steps] = pair;
        const auto laid = [&](std::size_t pattern) { return std::hypot(steps[pattern].along.x, steps[pattern].along.y) > 0.0F; };
        std::ranges::for_each(std::views::indices(stride) | std::views::filter(laid), [&](std::size_t pattern) {
            const auto control = [&](std::size_t index) -> std::optional<material_spacing_control> {
                const auto& number = record.numbers[index];
                const auto rate = rate_of(steps[pattern], steps[(index + 1U) * stride + pattern], double{number.nudged} - double{number.stated});
                const bool moves = std::ranges::any_of(std::bit_cast<std::array<float, 5U>>(rate), [](float held) static { return std::abs(held) > 0x1p-10F; });
                return moves ? std::optional{material_spacing_control{
                                   .place = number.place.c_str(),
                                   .unit = number.parameter->unit,
                                   .number = {.value = number.stated, .least = static_cast<float>(number.parameter->least), .most = static_cast<float>(number.parameter->most), .rate = rate},
                               }}
                             : std::nullopt;
            };
            const auto& own = made.controls.emplace_back(std::views::indices(record.numbers.size()) | std::views::transform(control) | std::views::join | std::ranges::to<std::vector>());
            made.rows.push_back(
                {.place = record.place.c_str(), .node = record.node, .steps = steps[pattern], .pattern = static_cast<std::uint32_t>(pattern), .controls = own.data(), .control_count = own.size()});
        });
    });
    return made;
}

// --- [MEASURING]

auto measured(const Program& program) -> std::expected<Spacing_rows, Failure> {
    const auto& library = *program.library;
    auto records = pattern_records(program.surfaces, *library.catalog, [&](std::string_view kernel) { return library.queue->library(std::string{kernel}) != nil; });
    std::deque<Record_bytes> variants{};
    std::vector<Question> questions{};
    const auto vary = [&](const Pattern_record& record) {
        const auto& node = program.surfaces.nodes[record.node];
        return each(std::views::indices(record.variants()), [&](std::size_t variant) {
            return with_made_lists(*library.catalog->record(node.stage), record.written(node.made, variant), node.place).transform([&](Record_bytes made) {
                questions.push_back({.kernel = record.kernel, .record = variants.emplace_back(std::move(made)), .at = record.at});
            });
        });
    };
    const auto read = [&](id<MTLBuffer> _Nullable found) {
        auto left = data::outcomes::borrowed(static_cast<const shading_pattern_steps*>(found.contents), questions.size() * material_stated_steps_limit);
        std::vector<std::span<const shading_pattern_steps>> steps{};
        std::ranges::for_each(records, [&](const Pattern_record& record) {
            const auto own = steps.emplace_back(left.first(record.variants() * material_stated_steps_limit));
            left = left.subspan(own.size());
        });
        return spacing_rows(std::move(records), steps);
    };
    return each(records, vary).and_then([&] { return asked(library, questions, material_stated_steps_limit * sizeof(shading_pattern_steps)); }).transform(read);
}

}
}

using graphics::materials::fitted;
using graphics::materials::Side;
using graphics::materials::sizes_near;
using graphics::materials::solved;
using graphics::materials::Spacing_rows;
using graphics::materials::turned;

// --- [INTERFACE]

auto material_spacing_fit_read(shading_pattern_steps steps, material_tile tile) noexcept -> material_spacing_fit {
    const auto lines = turned(steps);
    const auto needed = fitted(steps, tile, 1.0F);

    struct Line {
        float spacing;
        float lean;
    };

    const auto line = [&](float x, float y) {
        const auto right = x * needed.across.x + y * needed.across.y;
        const auto down = x * needed.down.x + y * needed.down.y;
        return Line{.spacing = 1.0F / std::hypot(right, down) - 1.0F, .lean = std::atan2(x * down - y * right, x * right + y * down)};
    };
    const auto apart = line(lines.cosine, lines.sine);
    const auto over = shading_pattern_is_crossed(lines) ? line(-lines.sine, lines.cosine) : Line{};
    const auto asked = (tile.width > 0.0F ? shading_pattern_side_flags_across : 0U) | (tile.height > 0.0F ? shading_pattern_side_flags_down : 0U);
    return {
        .spacing = {apart.spacing, over.spacing},
        .lean = {apart.lean, over.lean},
        .change = needed.change,
        .cuts = static_cast<shading_pattern_side_flags>(asked & ~fitted(steps, tile, tile.stretch).closes),
    };
}

auto material_spacings_across_read(const shading_pattern_steps* _Nullable patterns, size_t count, material_tile tile) noexcept -> material_tile_sizes {
    return sizes_near(data::outcomes::borrowed(patterns, count), Side::across, tile.width, tile.stretch);
}

auto material_spacings_down_read(const shading_pattern_steps* _Nullable patterns, size_t count, material_tile tile) noexcept -> material_tile_sizes {
    return sizes_near(data::outcomes::borrowed(patterns, count), Side::down, tile.height, tile.stretch);
}

auto material_spacing_value_read(shading_pattern_steps steps, material_spacing_number number, material_tile tile) noexcept -> material_spacing_value {
    const auto found = solved(steps, number, tile);
    return {.value = found.value, .change = found.change};
}

auto material_program_spacings_read(material_program* program, const material_spacing* _Nullable* _Nonnull spacings, size_t* count, void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return graphics::materials::answered(data::outcomes::borrowed(error), contain([&] {
        const auto& state = *program->state;
        const std::scoped_lock held{state.spacings_guard};
        const auto keep = [&] {
            return graphics::materials::measured(state).transform([&](Spacing_rows rows) {
                const auto kept = std::make_shared<const Spacing_rows>(std::move(rows));
                state.spacings = {kept, &kept->rows};
            });
        };
        return (state.spacings ? std::expected<void, Failure>{} : keep()).transform([&] {
            *spacings = state.spacings->data();
            *count = state.spacings->size();
        });
    }));
}

#pragma clang assume_nonnull end
