#include "weave.hpp"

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
#include <span>
#include <string>
#include <string_view>
#include <system_error>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "graphics/materials/catalog.hpp"
#include "graphics/materials/library.h"
#include "graphics/materials/records.hpp"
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

struct Strand {
    std::size_t color{};
    double spacing{};
    double thickness{};

    auto operator==(const Strand&) const -> bool = default;
};

struct Member {
    Member(std::string_view called, std::optional<glz::generic> held)
        : name{called}, value{std::move(held)} {}

    std::string_view name;
    std::optional<glz::generic> value;
};

struct Drawdown {
    std::vector<std::vector<bool>> raised;
    std::vector<std::size_t> threading;
    std::vector<std::size_t> treadling;
};

auto trimmed(std::string_view text [[clang::lifetimebound]]) -> std::string_view {
    const auto first = std::min(text.find_first_not_of(" \t\r"), text.size());
    return text.substr(first, text.find_last_not_of(" \t\r") + 1U - first);
}

auto lowered(std::string_view text) -> std::string {
    return text | std::views::transform([](char letter) static { return letter >= 'A' && letter <= 'Z' ? static_cast<char>(letter - 'A' + 'a') : letter; }) | std::ranges::to<std::string>();
}

struct Weaving_file {
    std::map<std::string, std::map<std::string, std::string>> sections{};

    auto stated(std::string_view section, std::string_view key) const [[clang::lifetimebound]] -> std::string_view {
        const auto found = [](const auto& rows [[clang::lifetimebound]], std::string_view name) static {
            const auto held = rows.find(std::string{name});
            return data::outcomes::borrowed(held != rows.end() ? &held->second : nullptr);
        };
        const auto row = found(sections, section).and_then([&](const auto& rows [[clang::lifetimebound]]) { return found(rows, key); });
        return row ? std::string_view{*row} : std::string_view{};
    }

    auto numbers(std::string_view section, std::string_view key) const -> std::vector<double> {
        const auto text = stated(section, key);
        return text.substr(0U, text.find(';'))
               | std::views::split(',')
               | std::views::transform([](const auto& part) static {
                     const std::string_view held{part};
                     const auto digits = held.substr(std::min(held.find_first_not_of(" \t+"), held.size()));
                     double value{};
                     return std::from_chars(std::to_address(digits.begin()), std::to_address(digits.end()), value).ec == std::errc{} && std::isfinite(value) ? std::optional{value} : std::nullopt;
                 })
               | std::views::join
               | std::ranges::to<std::vector<double>>();
    }

    auto number(std::string_view section, std::string_view key, double absent = 0.0) const -> double { return numbers(section, key).empty() ? absent : numbers(section, key).front(); }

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

    auto lists(std::string_view section) const -> bool { return sections.contains(std::string{section}) && (stated("contents", section).empty() || holds("contents", section)); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [READING]

auto read_file(std::string_view text) -> Weaving_file {
    struct Reading {
        Weaving_file file;
        std::string section;
    };

    return std::ranges::fold_left(text | std::views::split('\n'), Reading{}, [](Reading held, const auto& row) static {
        const auto line = trimmed(std::string_view{row});
        const auto equals = line.find('=');
        const bool opens = line.starts_with('[') && line.contains(']');
        const bool states = !opens && !line.starts_with(';') && equals != std::string_view::npos;
        auto section = opens ? lowered(trimmed(line.substr(1U, line.find(']') - 1U))) : std::move(held.section);
        held.file.sections[section].insert_range(std::views::repeat(std::pair{lowered(trimmed(line.substr(0U, equals))), std::string{trimmed(line.substr(equals + 1U))}}, states ? 1 : 0));
        return Reading{.file = std::move(held.file), .section = std::move(section)};
    }).file;
}

auto place_among(std::vector<std::vector<std::size_t>>& kinds, const std::vector<std::size_t>& wanted) -> std::size_t {
    const auto found = std::ranges::find(kinds, wanted);
    const auto place = static_cast<std::size_t>(found - kinds.begin());
    kinds.insert(kinds.end(), found == kinds.end() ? 1U : 0U, wanted);
    return place;
}

auto drawdown_of(const Weaving_file& file) -> Drawdown {
    const auto drawn = [&](std::string_view section, std::size_t threads, std::size_t alone) {
        auto kinds = std::views::indices(alone) | std::views::transform([](std::size_t index) static { return std::vector{index + 1U}; }) | std::ranges::to<std::vector>();
        auto lines = std::views::indices(threads) | std::views::transform([&](std::size_t index) { return place_among(kinds, file.counts(section, index + 1U)); }) | std::ranges::to<std::vector>();
        return std::pair{std::move(kinds), std::move(lines)};
    };
    const bool lifted = file.lists("liftplan") && !file.lists("treadling");
    const bool rising = file.holds("weaving", "rising shed");
    auto [columns, threading] = drawn("threading", file.count("warp", "threads"), file.count("weaving", "shafts"));
    auto [rows, treadling] = drawn(lifted ? "liftplan" : "treadling", file.count("weft", "threads"), lifted ? 0U : file.count("weaving", "treadles"));
    const auto moves = [&](const std::vector<std::size_t>& pressed, const std::vector<std::size_t>& shafts) {
        const auto tied = [&](std::size_t shaft) { return std::ranges::any_of(pressed, [&](std::size_t treadle) { return std::ranges::contains(file.counts("tieup", treadle), shaft); }); };
        return std::ranges::any_of(shafts, [&](std::size_t shaft) { return lifted ? std::ranges::contains(pressed, shaft) : tied(shaft); });
    };
    return {
        .raised = rows | std::views::transform([&](const auto& pressed) {
            return columns | std::views::transform([&](const auto& shafts) { return moves(pressed, shafts) == rising; }) | std::ranges::to<std::vector<bool>>();
        }) | std::ranges::to<std::vector>(),
        .threading = std::move(threading),
        .treadling = std::move(treadling),
    };
}

auto strands_of(const Weaving_file& file, const Side& side) -> std::vector<Strand> {
    const auto unit = lowered(file.stated(side.name, "units"));
    const double meters = unit.starts_with("inch") ? 0.0254 : unit.starts_with("deci") ? 0.0254 / 720.0 : 1.0 / centimeters;
    const auto section = [&](std::string_view kind) { return std::format("{} {}", side.name, kind); };
    const auto color = file.number(side.name, "color");
    const auto spacing = file.number(side.name, "spacing", file.number(side.name, "thickness"));
    const auto thickness = file.number(side.name, "thickness");
    return std::views::indices(file.count(side.name, "threads")) | std::views::transform([&](std::size_t index) {
        const auto own = [&](std::string_view kind, double usual) { return file.number(section(kind), std::to_string(index + 1U), usual); };
        return Strand{.color = static_cast<std::size_t>(std::max(own("colors", color), 0.0)), .spacing = own("spacing", spacing) * meters, .thickness = own("thickness", thickness) * meters};
    }) | std::ranges::to<std::vector>();
}

auto object(std::vector<Member> members) -> glz::generic {
    glz::generic::object_t made{};
    std::ranges::for_each(members, [&](Member& row) { set(made, row.name, std::move(row.value)); });
    return glz::generic(std::move(made));
}

auto listed(auto&& rows, auto made) -> glz::generic { return std::forward<decltype(rows)>(rows) | std::views::transform(made) | std::ranges::to<glz::generic::array_t>(); }

// --- [WRITING]

auto held_number(const glz::generic& of, std::string_view key) -> double {
    const auto stated = member(of, key);
    return stated && stated->is_object() ? number_in(*stated, "value") : number_in(of, key);
}

auto entry_in(const glz::generic& of, std::string_view key, std::span<const glz::generic> list [[clang::lifetimebound]]) -> std::optional<const glz::generic&> {
    const auto name = text_in(of, key);
    const auto named = std::ranges::find_if(list, [&](const glz::generic& row) { return !name.empty() && text_in(row, "name") == name; });
    const auto index = static_cast<std::size_t>(std::max(held_number(of, key), 0.0));
    return named != list.end() ? std::optional<const glz::generic&>{*named} : index > 0U && index <= list.size() ? std::optional<const glz::generic&>{list[index - 1U]} : std::nullopt;
}

struct Wound_strand {
    std::array<double, 3U> color{};
    double spacing{};
    double thickness{};
};

auto strands_of(const glz::generic& weave, const Side& side) -> std::vector<Wound_strand> {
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
        Wound_strand made{.spacing = own > 0.0 ? own : pitch, .thickness = yarn ? held_number(*yarn, "diameter") : 0.0};
        std::ranges::transform(color | std::views::take(made.color.size()), made.color.begin(), [](const glz::generic& lane) static { return lane.is_number() ? lane.get_number() : 0.0; });
        return std::pair{made, static_cast<std::size_t>(held_number(held, "count"))};
    };
    const auto stated = order ? rows_in(*order, "runs") : std::span<const glz::generic>{};
    const auto one = object({{"count", glz::generic(1.0)}});

    struct Winding {
        std::vector<Wound_strand> strands;
        double gap;
    };

    auto wound = std::ranges::fold_left(stated.empty() ? std::span{&one, 1UZ} : stated, Winding{}, [&](Winding held, const glz::generic& row) {
        const auto [strand, count] = run(row);
        const auto first = held.strands.size();
        held.strands.insert(held.strands.end(), count, strand);
        std::ranges::for_each(held.strands | std::views::drop(first) | std::views::take(1), [&](Wound_strand& next) { next.spacing += std::exchange(held.gap, 0.0); });
        held.gap += count == 0U ? strand.spacing : 0.0;
        return held;
    }).strands;
    const auto once = wound.size();
    const auto back = wound | std::views::reverse | std::views::take(order && held_number(*order, "mirrored") > 0.0 ? once : 0U) | std::ranges::to<std::vector>();
    wound.append_range(back);
    return wound;
}

auto drawdown_of(const glz::generic& ground) -> Drawdown {
    const auto letters = rows_in(ground, "letters");
    const auto squares = rows_in(ground, "squares");
    const auto across = std::max(static_cast<std::size_t>(held_number(ground, "columns")), 1UZ);
    const auto rows = std::max(squares.size() / across, 1UZ);
    const auto lines = [&](std::string_view key, std::string_view one, std::size_t count) {
        auto held =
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
    return std::forward<decltype(numbers)>(numbers)
           | std::views::transform([](std::size_t number) static { return std::to_string(number); })
           | std::views::join_with(std::string_view{","})
           | std::ranges::to<std::string>();
}

auto section_text(std::string_view name, auto&& rows) -> std::string {
    return std::format("\n[{}]\n{}", name, std::views::zip(std::views::iota(1U), std::forward<decltype(rows)>(rows)) | std::views::transform([](const auto& row) static {
        return std::format("{}={}\n", std::get<0>(row), std::get<1>(row));
    }) | std::views::join | std::ranges::to<std::string>());
}

}

auto is_weaving_file(std::string_view text) -> bool {
    return std::ranges::any_of(text | std::views::split('\n'), [](const auto& row) static { return lowered(trimmed(std::string_view{row})).starts_with("[wif]"); });
}

auto weave_of(std::string_view text, const std::optional<glz::generic>& standing) -> std::expected<glz::generic, Refusal> {
    const auto file = read_file(text);
    const auto plan = drawdown_of(file);
    const auto range = file.numbers("color palette", "range");
    const double least = range.size() > 1U ? range[0] : 0.0;
    const double most = range.size() > 1U ? range[1] : 255.0;
    const std::array strands{strands_of(file, sides[0]), strands_of(file, sides[1])};
    const std::array usual{strands[0].empty() ? Strand{} : strands[0].front(), strands[1].empty() ? Strand{} : strands[1].front()};
    const auto colored = [&](std::size_t color) { return file.numbers("color table", std::to_string(color)).size() == 3U; };
    const auto dye_name = [](std::size_t color) static { return std::format("color_{}", color); };
    const auto yarn_name = [](std::size_t side, double thickness) static { return std::format("{}_{:.0f}_um", side == 0U ? "warp" : "weft", thickness * 1.0e6); };

    const auto spun = [&](std::size_t side, double thickness) {
        const auto held = standing.and_then([side](const glz::generic& weave [[clang::lifetimebound]]) { return member(weave, sides[side].name); })
                              .and_then([](const glz::generic& yarns [[clang::lifetimebound]]) static { return member(yarns, "yarn"); });
        auto made = held && held->is_object() ? held->get_object() : object({{"base", glz::generic(std::string_view{"cable_cotton"})}}).get_object();
        set(made, "diameter", thickness > 0.0 ? std::optional{glz::generic(thickness)} : std::nullopt);
        return glz::generic(std::move(made));
    };
    const auto wound = [&](std::size_t side) {
        const auto run = [&](const auto& same) {
            const Strand& own = same.front();
            return object(
                {{"count", glz::generic(static_cast<double>(std::ranges::distance(same)))},
                    {"dye", colored(own.color) ? std::optional{glz::generic(dye_name(own.color))} : std::nullopt},
                    {"yarn", std::is_neq(own.thickness <=> usual[side].thickness) ? std::optional{glz::generic(yarn_name(side, own.thickness))} : std::nullopt},
                    {"pitch", std::is_neq(own.spacing <=> usual[side].spacing) ? std::optional{glz::generic(own.spacing)} : std::nullopt}});
        };
        return object({{"runs", listed(strands[side] | std::views::chunk_by(std::equal_to{}), run)}, {"mirrored", glz::generic(0.0)}});
    };
    const auto system = [&](std::size_t side) {
        const auto& own = usual[side];
        const auto stated = [](double length) static { return length > 0.0 ? std::optional{glz::generic(length)} : std::nullopt; };
        const auto yarn = [&] { return standing ? object({{"diameter", stated(own.thickness)}}) : spun(side, own.thickness > 0.0 ? own.thickness : own.spacing); };
        return object({{"yarn", yarn()}, {"pitch", stated(own.spacing)}});
    };
    const auto creel = [&] {
        std::map<std::string, glz::generic> kinds{};
        std::ranges::for_each(std::views::indices(sides.size()), [&](std::size_t side) {
            std::ranges::for_each(strands[side] | std::views::filter([&](const Strand& own) { return std::is_neq(own.thickness <=> usual[side].thickness); }), [&](const Strand& own) {
                const auto name = yarn_name(side, own.thickness);
                kinds.try_emplace(name,
                    object(
                        {{"name", glz::generic(name)},
                            {"yarn", spun(side, own.thickness)},
                            {"pitch", glz::generic(usual[side].spacing)},
                            {"crimp", glz::generic(0.5)},
                            {"compression", glz::generic(0.3)}}));
            });
        });
        return listed(kinds | std::views::values, std::identity{});
    };
    const auto dyes = [&] {
        auto used = std::views::concat(strands[0], strands[1]) | std::views::transform(&Strand::color) | std::views::filter(colored) | std::ranges::to<std::vector>();
        std::ranges::sort(used);
        const auto doubled = std::ranges::unique(used);
        used.erase(doubled.begin(), doubled.end());
        return listed(used, [&](std::size_t color) {
            const auto level = [&](double lane) { return glz::generic(double{shading_srgb_decoded(static_cast<float>(std::clamp((lane - least) / (most - least), 0.0, 1.0)))}); };
            return object({{"name", glz::generic(dye_name(color))}, {"color", listed(file.numbers("color table", std::to_string(color)), level)}});
        });
    };
    const auto ground = [&] {
        const auto numbered = [](std::string_view key) static { return [key](std::size_t line) { return object({{key, glz::generic(static_cast<double>(line + 1U))}}); }; };
        const auto row = [](const std::vector<bool>& raised) static {
            return glz::generic(raised | std::views::transform([](bool up) static { return up ? 'x' : '.'; }) | std::ranges::to<std::string>());
        };
        return object(
            {{"base", glz::generic(std::string_view{"squared"})},
                {"columns", glz::generic(static_cast<double>(plan.raised.front().size()))},
                {"squares", listed(plan.raised, row)},
                {"threading", listed(plan.threading, numbered("shaft"))},
                {"treadling", listed(plan.treadling, numbered("treadle"))}});
    };
    const auto weave = [&] {
        auto made = object({{"warp", system(0U)}, {"weft", system(1U)}, {"creel", creel()}, {"ends", wound(0U)}, {"picks", wound(1U)}, {"dyes", dyes()}, {"ground", ground()}}).get_object();
        set(made, "stage", standing ? std::nullopt : text_json("material_weave"));
        set(made, "base", standing ? std::nullopt : text_json("canvas"));
        set(made, "source", standing ? std::nullopt : text_json(file.stated("text", "title")));
        return glz::generic(std::move(made));
    };
    return plan.threading.empty() || plan.treadling.empty() || plan.raised.front().empty() ? refused(material_refusal_malformed, {}, "is a weaving file without its warp, weft, threading or treadling")
           : most <= least                                                                 ? refused(material_refusal_malformed, {}, "is a weaving file whose palette spans no range")
                                                                                           : std::expected<glz::generic, Refusal>{weave()};
}

auto weaving_file(const glz::generic& weave, const std::string& place) -> std::expected<std::string, Refusal> {
    const auto drawn = member(weave, "ground");
    const auto write = [&](const glz::generic& ground) {
        const auto plan = drawdown_of(ground);
        const std::array wound{strands_of(weave, sides[0]), strands_of(weave, sides[1])};
        const auto together = [](std::size_t lines, std::size_t threads) static {
            const auto common = std::lcm(lines, threads);
            return common <= std::size_t{field_rows_limit} ? common : lines;
        };
        const std::array threads{together(plan.threading.size(), wound[0].size()), together(plan.treadling.size(), wound[1].size())};
        const auto strand = [&](std::size_t side, std::size_t index) -> const Wound_strand& { return wound[side][index % wound[side].size()]; };
        const auto each_strand = [&](std::size_t side) { return std::views::indices(threads[side]) | std::views::transform([&strand, side](std::size_t index) { return strand(side, index); }); };
        std::vector<std::array<double, 3U>> palette{};
        std::ranges::for_each(wound | std::views::join, [&](const Wound_strand& own) { palette.insert(palette.end(), std::ranges::contains(palette, own.color) ? 0U : 1U, own.color); });
        const auto color_of = [&](const Wound_strand& own) { return static_cast<std::size_t>(std::ranges::find(palette, own.color) - palette.begin()) + 1U; };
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
        const auto lines = [](const std::vector<std::size_t>& held, std::size_t count) {
            return std::views::indices(count) | std::views::transform([&held](std::size_t index) { return held[index % held.size()] + 1U; });
        };
        const auto summary = [&](std::size_t side, std::string_view name) {
            const auto& own = wound[side].front();
            return std::format("\n[{}]\nThreads={}\nColor={}\nUnits=Centimeters\nSpacing={}\nThickness={}\n", name, threads[side], color_of(own), length(own.spacing), length(own.thickness));
        };
        const auto details = [&](std::size_t side, std::string_view name) {
            const auto varies = [&](auto lane) { return std::ranges::any_of(wound[side], [&](const Wound_strand& own) { return lane(own) != lane(wound[side].front()); }); };
            const auto table = [&](std::string_view kind, auto lane) {
                return varies(lane) ? section_text(std::format("{} {}", name, kind), each_strand(side) | std::views::transform(lane)) : std::string{};
            };
            return table("COLORS", color_of) + table("SPACING", [&](const Wound_strand& own) { return length(own.spacing); })
                   + table("THICKNESS", [&](const Wound_strand& own) { return length(own.thickness); });
        };
        const auto body = std::format("\n[COLOR PALETTE]\nEntries={}\nRange=0,{:.0f}\n\n[WEAVING]\nShafts={}\nTreadles={}\nRising Shed=yes\n{}{}{}{}{}{}{}{}",
            palette.size(),
            color_range,
            plan.raised.front().size(),
            plan.raised.size(),
            summary(0U, "WARP"),
            summary(1U, "WEFT"),
            section_text("COLOR TABLE", palette | std::views::transform(triplet)),
            section_text("THREADING", lines(plan.threading, threads[0])),
            section_text("TIEUP", plan.raised | std::views::transform(shafts)),
            section_text("TREADLING", lines(plan.treadling, threads[1])),
            details(0U, "WARP"),
            details(1U, "WEFT"));
        const auto contents = body
                              | std::views::split('\n')
                              | std::views::filter([](const auto& row) static { return std::string_view{row}.starts_with('['); })
                              | std::views::transform([](const auto& row) static { return std::format("{}=yes\n", std::string_view{row}.substr(1U, std::string_view{row}.size() - 2U)); })
                              | std::views::join
                              | std::ranges::to<std::string>();
        return std::format("[WIF]\nVersion=1.1\nDate=April 20, 1997\nDevelopers=wif@mhsoft.com\nSource Program=Materials\n\n[CONTENTS]\n{}{}", contents, body);
    };
    const auto empty = [&] { return std::ranges::any_of(sides, [&](const Side& side) { return strands_of(weave, side).empty(); }); };
    return !drawn || std::ranges::any_of(sides, [&](const Side& side) { return !member(weave, side.name); })
               ? refused(material_refusal_unfit, place, "is no weave, which states a warp, a weft and a ground")
           : empty() ? refused(material_refusal_unfit, place, "winds no ends or no picks")
                     : std::expected<std::string, Refusal>{write(*drawn)};
}

}

#pragma clang assume_nonnull end
