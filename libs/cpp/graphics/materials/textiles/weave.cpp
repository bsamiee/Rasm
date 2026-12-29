#include "weave.hxx"

#include <glaze/json/generic_fwd.hpp>

#include <algorithm>
#include <array>
#include <charconv>
#include <cmath>
#include <compare>
#include <cstddef>
#include <expected>
#include <format>
#include <functional>
#include <iterator>
#include <map>
#include <memory>
#include <numeric>
#include <optional>
#include <ranges>
#include <set>
#include <span>
#include <string>
#include <string_view>
#include <system_error>
#include <tuple>
#include <utility>
#include <vector>

#include "data/outcomes/lookup.hxx"
#include "graphics/materials/catalog.hxx"
#include "graphics/materials/library.h"
#include "graphics/materials/records.hxx"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/field.h"

#pragma clang assume_nonnull begin

namespace graphics::materials {
namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr double color_range = 999.0;
constexpr double centimeters = 100.0;

// --- [TYPES] ---------------------------------------------------------------------------

struct Side {
    std::string_view name;
    std::string_view order;
};

constexpr std::array sides{Side{.name = "warp", .order = "ends"}, Side{.name = "weft", .order = "picks"}};

template <typename Color>
struct Strand {
    Color color{};
    double spacing{};
    double thickness{};

    auto operator==(const Strand& other) const -> bool { return std::is_eq(std::tie(color, spacing, thickness) <=> std::tie(other.color, other.spacing, other.thickness)); }
};

struct Drawdown {
    std::vector<std::vector<bool>> raised;
    std::vector<std::size_t> threading;
    std::vector<std::size_t> treadling;
};

template <typename Value>
struct Numbered {
    std::map<Value, std::size_t> indices;
    std::vector<Value> rows;

    auto number(Value value) -> std::size_t {
        const auto entry = indices.try_emplace(std::move(value), rows.size()).first;
        rows.resize(indices.size(), entry->first);
        return entry->second;
    }
};

auto trimmed(std::string_view text [[clang::lifetimebound]]) -> std::string_view {
    const auto first = std::min(text.find_first_not_of(" \t\r"), text.size());
    return text.substr(first, text.find_last_not_of(" \t\r") + 1U - first);
}

auto lowered(std::string_view text) -> std::string {
    return text | std::views::transform([](char letter) static { return letter >= 'A' && letter <= 'Z' ? static_cast<char>(letter - 'A' + 'a') : letter; }) | std::ranges::to<std::string>();
}

struct Weaving_file {
    std::map<std::string, std::map<std::string, std::string_view, std::less<>>, std::less<>> sections{};

    explicit Weaving_file(std::string_view text [[clang::lifetimebound]]) {
        const auto heading = [](std::string_view line) static { return line.starts_with('[') && line.contains(']'); };
        const auto lines = std::views::split('\n') | std::views::transform([](const auto& row) static { return trimmed(std::string_view{row}); });
        const auto entry = [](std::string_view line) static { return !line.starts_with(';') && line.contains('='); };
        std::ranges::for_each(text | lines | std::views::drop_while(std::not_fn(heading)) | std::views::chunk_by([&](auto, auto next) { return !heading(next); }), [&](const auto& group) {
            const auto title = group.front();
            auto& section = sections[lowered(trimmed(title.substr(1U, title.find(']') - 1U)))];
            std::ranges::for_each(group | std::views::drop(1) | std::views::filter(entry), [&](std::string_view line) {
                const auto equals = line.find('=');
                section.try_emplace(lowered(trimmed(line.substr(0U, equals))), trimmed(line.substr(equals + 1U)));
            });
        });
    }

    auto stated(std::string_view section, std::string_view key) const [[clang::lifetimebound]] -> std::string_view {
        return data::outcomes::find(sections, section).and_then([&](const auto& rows [[clang::lifetimebound]]) { return data::outcomes::find(rows, key); }).value_or(std::string_view{});
    }

    auto numbers(std::string_view section, std::string_view key) const [[clang::lifetimebound]] {
        const auto text = stated(section, key);
        return text.substr(0U, text.find(';')) | std::views::split(',') | std::views::transform([](const auto& part) static {
            const std::string_view held{part};
            const auto digits = held.substr(std::min(held.find_first_not_of(" \t+"), held.size()));
            double value{};
            return std::from_chars(std::to_address(digits.begin()), std::to_address(digits.end()), value).ec == std::errc{} && std::isfinite(value) ? std::optional{value} : std::nullopt;
        }) | std::views::join;
    }

    auto number(std::string_view section, std::string_view key, double absent = 0.0) const -> double {
        auto values = numbers(section, key);
        const auto first = values.begin();
        return first == values.end() ? absent : *first;
    }

    auto counts(std::string_view section, std::size_t key) const -> std::vector<std::size_t> {
        return numbers(section, std::to_string(key))
               | std::views::filter([](double value) static { return value >= 1.0 && value <= double{field_rows_limit}; })
               | std::views::transform([](double value) static { return static_cast<std::size_t>(value); })
               | std::ranges::to<std::vector>();
    }

    auto count(std::string_view section, std::string_view key) const -> std::size_t { return static_cast<std::size_t>(std::clamp(number(section, key), 0.0, double{field_rows_limit})); }

    auto holds(std::string_view section, std::string_view key) const -> bool {
        const auto text = lowered(stated(section, key));
        const auto word = std::string_view{text}.substr(0U, text.find_first_of("; \t"));
        return std::ranges::contains(std::array<std::string_view, 4U>{"true", "on", "yes", "1"}, word);
    }

    auto lists(std::string_view section) const -> bool { return sections.contains(section) && (stated("contents", section).empty() || holds("contents", section)); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [READING]

auto drawdown_of(const Weaving_file& file) -> Drawdown {
    const auto drawn = [&](std::string_view section, std::size_t threads, std::size_t alone) {
        Numbered<std::vector<std::size_t>> kinds;
        std::ranges::for_each(std::views::indices(alone), [&](std::size_t index) { return kinds.number({index + 1U}); });
        std::vector<std::size_t> lines(threads);
        std::ranges::for_each(std::views::indices(threads), [&](std::size_t index) { lines[index] = kinds.number(file.counts(section, index + 1U)); });
        return std::pair{std::move(kinds.rows), std::move(lines)};
    };
    const bool lifted = file.lists("liftplan") && !file.lists("treadling");
    const bool rising = file.holds("weaving", "rising shed");
    auto [columns, threading] = drawn("threading", file.count("warp", "threads"), file.count("weaving", "shafts"));
    auto [rows, treadling] = drawn(lifted ? "liftplan" : "treadling", file.count("weft", "threads"), lifted ? 0U : file.count("weaving", "treadles"));
    const auto lifts = [&](std::size_t treadle) { return file.counts("tieup", treadle); };
    return {
        .raised = rows | std::views::transform([&](const auto& pressed) {
            const auto raised = lifted ? pressed : pressed | std::views::transform(lifts) | std::views::join | std::ranges::to<std::vector>();
            return columns
                   | std::views::transform([&](const auto& shafts) { return std::ranges::any_of(shafts, [&](std::size_t shaft) { return std::ranges::contains(raised, shaft); }) == rising; })
                   | std::ranges::to<std::vector<bool>>();
        }) | std::ranges::to<std::vector>(),
        .threading = std::move(threading),
        .treadling = std::move(treadling),
    };
}

auto strands_of(const Weaving_file& file, const Side& side) -> std::vector<Strand<std::size_t>> {
    const auto unit = lowered(file.stated(side.name, "units"));
    const double meters = unit.starts_with("inch") ? 0.0254 : unit.starts_with("deci") ? 0.0254 / 720.0 : 1.0 / centimeters;
    const auto colors = std::format("{} colors", side.name);
    const auto spacings = std::format("{} spacing", side.name);
    const auto thicknesses = std::format("{} thickness", side.name);
    const auto color = file.number(side.name, "color");
    const auto thickness = file.number(side.name, "thickness");
    const auto spacing = file.number(side.name, "spacing", thickness);
    return std::views::indices(file.count(side.name, "threads")) | std::views::transform([&](std::size_t index) {
        const auto key = std::to_string(index + 1U);
        return Strand<std::size_t>{
            .color = static_cast<std::size_t>(std::max(file.number(colors, key, color), 0.0)),
            .spacing = file.number(spacings, key, spacing) * meters,
            .thickness = file.number(thicknesses, key, thickness) * meters
        };
    }) | std::ranges::to<std::vector>();
}

// --- [WRITING]

auto held_number(const glz::generic& of, std::string_view key) -> double {
    const auto stated = member(of, key);
    return stated && stated->is_object() ? number_in(*stated, "value") : as<double>(stated).value_or(0.0);
}

auto entry_in(const glz::generic& of, std::string_view key, std::span<const glz::generic> list [[clang::lifetimebound]]) -> std::optional<const glz::generic&> {
    const auto name = text_in(of, key);
    const auto index = name.empty() ? static_cast<std::size_t>(std::max(held_number(of, key), 0.0)) : 0UZ;
    return !name.empty()                        ? data::outcomes::find(list, name, [](const glz::generic& row [[clang::lifetimebound]]) static { return text_in(row, "name"); })
           : index > 0U && index <= list.size() ? std::optional<const glz::generic&>{list[index - 1U]}
                                                : std::nullopt;
}

auto strands_of(const glz::generic& weave, const Side& side) -> std::vector<Strand<std::array<double, 3U>>> {
    const auto usual = member(weave, side.name);
    const auto order = member(weave, side.order);
    const auto run = [&](const glz::generic& held) {
        const auto wound = entry_in(held, "yarn", rows_in(weave, "creel"));
        const auto yarns = wound ? wound : usual;
        const auto yarn = yarns.and_then([](const glz::generic& stated [[clang::lifetimebound]]) static { return member(stated, "yarn"); });
        const auto dye = entry_in(held, "dye", rows_in(weave, "dyes"));
        const auto color = dye ? rows_in(*dye, "color") : yarn ? rows_in(*yarn, "color") : std::span<const glz::generic>{};
        const double own = held_number(held, "pitch");
        const auto pitch = yarns.transform([](const glz::generic& stated) static { return held_number(stated, "pitch"); }).value_or(0.0);
        Strand<std::array<double, 3U>> made{.spacing = own > 0.0 ? own : pitch, .thickness = yarn ? held_number(*yarn, "diameter") : 0.0};
        std::ranges::transform(color | std::views::take(made.color.size()), made.color.begin(), [](const glz::generic& lane) static { return lane.is_number() ? lane.get_number() : 0.0; });
        return std::pair{made, static_cast<std::size_t>(held_number(held, "count"))};
    };
    const auto stated = order ? rows_in(*order, "runs") : std::span<const glz::generic>{};
    const auto one = json_object(glz::generic::object_t{}, "count", 1.0);

    struct Winding {
        std::vector<Strand<std::array<double, 3U>>> strands;
        double gap;
    };

    const auto runs = stated.empty() ? std::span{&one, 1UZ} : stated;
    const auto back = runs | std::views::reverse | std::views::take(order && held_number(*order, "mirrored") > 0.0 ? runs.size() : 0U);
    auto wound = std::ranges::fold_left(std::views::concat(runs, back), Winding{}, [&](Winding held, const glz::generic& row) {
        const auto [strand, count] = run(row);
        const auto first = held.strands.size();
        held.strands.insert(held.strands.end(), count, strand);
        std::ranges::for_each(held.strands | std::views::drop(first) | std::views::take(1), [&](auto& next) { next.spacing += std::exchange(held.gap, 0.0); });
        held.gap += count == 0U ? strand.spacing : 0.0;
        return held;
    });
    std::ranges::for_each(wound.strands | std::views::take(1), [&](auto& first) { first.spacing += wound.gap; });
    return std::move(wound.strands);
}

auto drawdown_of(const glz::generic& ground) -> Drawdown {
    const auto letters = rows_in(ground, "letters");
    const auto squares = rows_in(ground, "squares");
    const auto across = std::max(static_cast<std::size_t>(held_number(ground, "columns")), 1UZ);
    const auto rows = std::max(squares.size() / across, 1UZ);
    const auto lines = [&](std::string_view key, std::string_view one, std::size_t count) {
        const auto held =
            rows_in(ground, key) | std::views::transform([&](const glz::generic& row) { return static_cast<std::size_t>(std::max(held_number(row, one), 1.0)) - 1U; }) | std::ranges::to<std::vector>();
        return held.empty() ? std::views::indices(count) | std::ranges::to<std::vector>() : held;
    };
    return {
        .raised = std::views::indices(rows) | std::views::transform([&](std::size_t row) {
            return std::views::indices(across) | std::views::transform([&](std::size_t column) {
                const auto index = row * across + column;
                const auto letter = index < squares.size() ? entry_in(squares[index], "letter", letters) : std::nullopt;
                return letter && held_number(*letter, "raised") > 0.0;
            }) | std::ranges::to<std::vector<bool>>();
        }) | std::ranges::to<std::vector>(),
        .threading = lines("threading", "shaft", across),
        .treadling = lines("treadling", "treadle", rows),
    };
}

auto numbers_text(auto&& numbers) -> std::string {
    std::string text;
    std::ranges::for_each(numbers, [&](std::size_t number) { std::format_to(std::back_inserter(text), "{}{}", text.empty() ? "" : ",", number); });
    return text;
}

}

auto is_weaving_file(std::string_view text) -> bool {
    static constexpr std::string_view heading{"[wif]"};
    return std::ranges::any_of(text | std::views::split('\n'), [](const auto& row) static { return lowered(trimmed(std::string_view{row}).substr(0U, heading.size())) == heading; });
}

auto weave_of(std::string_view text, const std::optional<glz::generic>& standing) -> std::expected<glz::generic, Refusal> {
    const Weaving_file file{text};
    const auto plan = drawdown_of(file);
    const auto range = file.numbers("color palette", "range") | std::ranges::to<std::vector>();
    const double least = range.size() > 1U ? range[0] : 0.0;
    const double most = range.size() > 1U ? range[1] : 255.0;
    const std::array strands{strands_of(file, sides[0]), strands_of(file, sides[1])};
    const std::array usual{strands[0].empty() ? Strand<std::size_t>{} : strands[0].front(), strands[1].empty() ? Strand<std::size_t>{} : strands[1].front()};
    const auto indices = strands | std::views::join | std::views::transform(&Strand<std::size_t>::color) | std::ranges::to<std::set>();
    auto colors = indices
                  | std::views::transform([&](std::size_t index) { return std::pair{index, file.numbers("color table", std::to_string(index)) | std::ranges::to<std::vector>()}; })
                  | std::ranges::to<std::map>();
    std::erase_if(colors, [](const auto& row) static { return row.second.size() != 3U; });
    const auto dye_name = [](std::size_t color) static { return std::format("color_{}", color); };
    const auto yarn_name = [](std::size_t side, double thickness) static { return std::format("{}_{:.0f}_um", sides[side].name, thickness * 1.0e6); };

    const auto stated = [](double length) static { return length > 0.0 ? std::optional{glz::generic(length)} : std::nullopt; };
    const auto spun = [&](std::size_t side, double thickness) {
        const auto held = standing.and_then([side](const glz::generic& weave [[clang::lifetimebound]]) { return member(weave, sides[side].name); })
                              .and_then([](const glz::generic& yarns [[clang::lifetimebound]]) static { return member(yarns, "yarn"); });
        return json_object(held && held->is_object() ? *held : json_object(glz::generic::object_t{}, "base", "cable_cotton"), "diameter", stated(thickness));
    };
    const auto wound = [&](std::size_t side) {
        const auto run = [&](const auto& same) {
            const auto& own = same.front();
            return json_object(glz::generic::object_t{},
                "count",
                static_cast<double>(std::ranges::distance(same)),
                "dye",
                colors.contains(own.color) ? std::optional{glz::generic(dye_name(own.color))} : std::nullopt,
                "yarn",
                std::is_neq(own.thickness <=> usual[side].thickness) ? std::optional{glz::generic(yarn_name(side, own.thickness))} : std::nullopt,
                "pitch",
                std::is_neq(own.spacing <=> usual[side].spacing) ? std::optional{glz::generic(own.spacing)} : std::nullopt);
        };
        return json_object(glz::generic::object_t{}, "runs", json_array(strands[side] | std::views::chunk_by(std::equal_to{}), run), "mirrored", 0.0);
    };
    const auto system = [&](std::size_t side) {
        const auto& own = usual[side];
        auto yarn = standing ? json_object(glz::generic::object_t{}, "diameter", stated(own.thickness)) : spun(side, own.thickness > 0.0 ? own.thickness : own.spacing);
        return json_object(glz::generic::object_t{}, "yarn", std::move(yarn), "pitch", stated(own.spacing));
    };
    const auto creel = [&] {
        std::map<std::string, std::pair<std::size_t, double>> kinds;
        std::ranges::for_each(std::views::indices(sides.size()), [&](std::size_t side) {
            std::ranges::for_each(strands[side] | std::views::filter([&](const auto& own) { return std::is_neq(own.thickness <=> usual[side].thickness); }),
                [&](const auto& own) { kinds.try_emplace(yarn_name(side, own.thickness), side, own.thickness); });
        });
        return json_array(kinds, [&](const auto& row) {
            const auto& [side, thickness] = row.second;
            return json_object(glz::generic::object_t{}, "name", row.first, "yarn", spun(side, thickness), "pitch", usual[side].spacing, "crimp", 0.5, "compression", 0.3);
        });
    };
    const auto dyes = [&] {
        return json_array(colors, [&](const auto& row) {
            const auto level = [&](double lane) { return glz::generic(double{shading_srgb_decoded(static_cast<float>(std::clamp((lane - least) / (most - least), 0.0, 1.0)))}); };
            return json_object(glz::generic::object_t{}, "name", glz::generic(dye_name(row.first)), "color", json_array(row.second, level));
        });
    };
    const auto ground = [&] {
        const auto numbered = [](std::string_view key [[clang::lifetimebound]]) static {
            return [key](std::size_t line) { return json_object(glz::generic::object_t{}, key, static_cast<double>(line + 1U)); };
        };
        const auto row = [](const std::vector<bool>& raised) static {
            return glz::generic(raised | std::views::transform([](bool up) static { return up ? 'x' : '.'; }) | std::ranges::to<std::string>());
        };
        return json_object(glz::generic::object_t{},
            "base",
            "squared",
            "columns",
            static_cast<double>(plan.raised.front().size()),
            "squares",
            json_array(plan.raised, row),
            "threading",
            json_array(plan.threading, numbered("shaft")),
            "treadling",
            json_array(plan.treadling, numbered("treadle")));
    };
    const auto weave = [&] {
        const auto fresh = [&](std::string_view word) { return standing ? std::nullopt : text_json(word); };
        return json_object(glz::generic::object_t{},
            sides[0].name,
            system(0U),
            sides[1].name,
            system(1U),
            "creel",
            creel(),
            sides[0].order,
            wound(0U),
            sides[1].order,
            wound(1U),
            "dyes",
            dyes(),
            "ground",
            ground(),
            "stage",
            fresh("material_weave"),
            "base",
            fresh("canvas"),
            "source",
            fresh(file.stated("text", "title")));
    };
    return plan.threading.empty() || plan.treadling.empty() || plan.raised.front().empty() ? refused(material_refusal_malformed, {}, "is a weaving file without its warp, weft, threading or treadling")
           : most <= least                                                                 ? refused(material_refusal_malformed, {}, "is a weaving file whose palette spans no range")
                                                                                           : std::expected<glz::generic, Refusal>{weave()};
}

auto weaving_file(const glz::generic& weave, const std::string& place) -> std::expected<std::string, Refusal> {
    const auto drawn = member(weave, "ground");
    const std::array wound{strands_of(weave, sides[0]), strands_of(weave, sides[1])};
    const auto write = [&](const glz::generic& ground) {
        const auto plan = drawdown_of(ground);
        const auto together = [](std::size_t lines, std::size_t threads) static {
            const auto common = std::lcm(lines, threads);
            return common <= std::size_t{field_rows_limit} ? common : lines;
        };
        const std::array threads{together(plan.threading.size(), wound[0].size()), together(plan.treadling.size(), wound[1].size())};
        const auto repeated = [](const auto& rows [[clang::lifetimebound]], std::size_t count) static {
            return std::views::indices(count) | std::views::transform([&rows](std::size_t index) -> const auto& { return rows[index % rows.size()]; });
        };
        Numbered<std::array<double, 3U>> palette;
        std::ranges::for_each(wound | std::views::join, [&](const auto& own) { return palette.number(own.color); });
        const auto color_of = [&](const auto& own) { return palette.indices.find(own.color)->second + 1U; };
        const auto length = [](double meters) static { return std::format("{:.6g}", meters * centimeters); };

        const auto shafts = [](const std::vector<bool>& raised) static {
            return numbers_text(
                std::views::indices(raised.size()) | std::views::filter([&](std::size_t shaft) { return raised[shaft]; }) | std::views::transform([](std::size_t shaft) static { return shaft + 1U; }));
        };
        const auto triplet = [](const std::array<double, 3U>& color) static {
            return numbers_text(color | std::views::transform([](double level) static {
                return static_cast<std::size_t>(std::lround(double{shading_srgb_encoded(static_cast<float>(std::clamp(level, 0.0, 1.0)))} * color_range));
            }));
        };
        const auto lines = [&](const auto& held, std::size_t count) { return repeated(held, count) | std::views::transform([](std::size_t index) static { return index + 1U; }); };
        std::string contents;
        std::string body;
        const auto section = [&](std::string_view name) {
            std::format_to(std::back_inserter(contents), "{}=yes\n", name);
            std::format_to(std::back_inserter(body), "\n[{}]\n", name);
        };
        const auto table = [&](std::string_view name, auto&& rows) {
            section(name);
            std::ranges::for_each(std::views::enumerate(std::forward<decltype(rows)>(rows)), [&](const auto& row) {
                const auto& [index, entry] = row;
                std::format_to(std::back_inserter(body), "{}={}\n", index + 1, entry);
            });
        };
        constexpr std::array<std::string_view, sides.size()> names{"WARP", "WEFT"};
        section("COLOR PALETTE");
        std::format_to(std::back_inserter(body), "Entries={}\nRange=0,{:.0f}\n", palette.rows.size(), color_range);
        section("WEAVING");
        std::format_to(std::back_inserter(body), "Shafts={}\nTreadles={}\nRising Shed=yes\n", plan.raised.front().size(), plan.raised.size());
        std::ranges::for_each(std::views::indices(sides.size()), [&](std::size_t side) {
            const auto& own = wound[side].front();
            section(names[side]);
            std::format_to(std::back_inserter(body), "Threads={}\nColor={}\nUnits=Centimeters\nSpacing={}\nThickness={}\n", threads[side], color_of(own), length(own.spacing), length(own.thickness));
        });
        table("COLOR TABLE", palette.rows | std::views::transform(triplet));
        table("THREADING", lines(plan.threading, threads[0]));
        table("TIEUP", plan.raised | std::views::transform(shafts));
        table("TREADLING", lines(plan.treadling, threads[1]));
        std::ranges::for_each(std::views::indices(sides.size()), [&](std::size_t side) {
            const auto column = [&](std::string_view kind, auto lane) {
                const auto first = lane(wound[side].front());
                const auto title = std::ranges::all_of(wound[side], [&](const auto& own) { return lane(own) == first; }) ? std::nullopt : std::optional{std::format("{} {}", names[side], kind)};
                std::ranges::for_each(title, [&](const auto& name) { table(name, repeated(wound[side], threads[side]) | std::views::transform(lane)); });
            };
            column("COLORS", color_of);
            column("SPACING", [&](const auto& own) { return length(own.spacing); });
            column("THICKNESS", [&](const auto& own) { return length(own.thickness); });
        });
        return std::format("[WIF]\nVersion=1.1\nDate=April 20, 1997\nDevelopers=wif@mhsoft.com\nSource Program=Materials\n\n[CONTENTS]\n{}{}", contents, body);
    };
    return !drawn || std::ranges::any_of(sides, [&](const Side& side) { return !member(weave, side.name); })
               ? refused(material_refusal_unfit, place, "is no weave, which states a warp, a weft and a ground")
           : std::ranges::any_of(wound, std::ranges::empty) ? refused(material_refusal_unfit, place, "winds no ends or no picks")
                                                            : std::expected<std::string, Refusal>{write(*drawn)};
}

}

#pragma clang assume_nonnull end
