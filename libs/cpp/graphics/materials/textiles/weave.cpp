#include "weave.hxx"

#include <glaze/json/generic_fwd.hpp>

#include <algorithm>
#include <array>
#include <charconv>
#include <cmath>
#include <compare>
#include <cstddef>
#include <expected>
#include <flat_map>
#include <flat_set>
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
#include <tuple>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "graphics/materials/catalog.hxx"
#include "graphics/materials/library.h"
#include "graphics/materials/records.hxx"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/field.h"

#pragma clang assume_nonnull begin

namespace graphics::materials {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Side {
    std::string_view name;
    std::string_view order;
    std::string_view heading;
};

template <typename Color>
struct Strand {
    Color color{};
    double spacing{};
    double thickness{};

    auto operator==(const Strand& other) const -> bool { return std::is_eq(std::tie(color, spacing, thickness) <=> std::tie(other.color, other.spacing, other.thickness)); }
};

template <typename Value>
struct Numbered {
    std::map<Value, std::size_t> indices{};
    std::vector<Value> rows{};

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

constexpr auto lower(char letter) noexcept -> char { return letter >= 'A' && letter <= 'Z' ? static_cast<char>(letter - 'A' + 'a') : letter; }

struct Text_less {
    static constexpr auto operator()(std::string_view left, std::string_view right) -> bool { return std::ranges::lexicographical_compare(left, right, {}, lower, lower); }
};

auto numbers_in(std::string_view text [[clang::lifetimebound]]) {
    return text.substr(0U, text.find(';')) | std::views::split(',') | std::views::transform([](const auto& part) static {
        const std::string_view held{part};
        const auto digits = held.substr(std::min(held.find_first_not_of(" \t+"), held.size()));
        double value{};
        return std::from_chars(std::to_address(digits.begin()), std::to_address(digits.end()), value).ec == std::errc{} && std::isfinite(value) ? std::optional{value} : std::nullopt;
    }) | std::views::join;
}

struct Section {
    struct Entry {
        std::string_view key;
        std::string_view value;
    };

    std::vector<Entry> rows{};

    auto stated(std::string_view key) const [[clang::lifetimebound]] -> std::string_view {
        const auto found = std::ranges::lower_bound(rows, key, Text_less{}, &Entry::key);
        return found != rows.end() && !Text_less{}(key, found->key) ? found->value : std::string_view{};
    }

    auto holds(std::string_view key, bool absent = false) const -> bool {
        const auto text = stated(key);
        const auto word = text.substr(0U, text.find_first_of("; \t"));
        constexpr std::array<std::string_view, 4U> positive{"true", "on", "yes", "1"};
        return text.empty() ? absent : std::ranges::any_of(positive, [&](std::string_view yes) { return std::ranges::equal(word, yes, {}, lower); });
    }

    auto number(std::string_view key, double absent = 0.0) const -> double {
        auto values = numbers_in(stated(key));
        const auto first = values.begin();
        return first == values.end() ? absent : *first;
    }

    auto counts(std::size_t key) const -> std::vector<std::size_t> {
        return numbers_in(stated(std::to_string(key)))
               | std::views::filter([](double value) static { return value >= 1.0 && value <= double{field_rows_limit}; })
               | std::views::transform([](double value) static { return static_cast<std::size_t>(value); })
               | std::ranges::to<std::vector>();
    }

    auto count(std::string_view key) const -> std::size_t { return static_cast<std::size_t>(std::clamp(number(key), 0.0, double{field_rows_limit})); }
};

struct Weaving_file {
    std::flat_map<std::string_view, Section, Text_less> sections{};

    explicit Weaving_file(std::string_view text [[clang::lifetimebound]]) {
        const auto heading = [](std::string_view line) static { return line.starts_with('[') && line.contains(']'); };
        const auto lines = std::views::split('\n') | std::views::transform([](const auto& row) static { return trimmed(std::string_view{row}); });
        const auto entry = [](std::string_view line) static { return !line.starts_with(';') && line.contains('='); };
        std::ranges::for_each(text | lines | std::views::drop_while(std::not_fn(heading)) | std::views::chunk_by([&](auto, auto next) { return !heading(next); }), [&](const auto& group) {
            const auto title = group.front();
            auto& section = sections[trimmed(title.substr(1U, title.find(']') - 1U))];
            std::ranges::for_each(group | std::views::drop(1) | std::views::filter(entry), [&](std::string_view line) {
                const auto equals = line.find('=');
                section.rows.push_back({.key = trimmed(line.substr(0U, equals)), .value = trimmed(line.substr(equals + 1U))});
            });
        });
        std::ranges::for_each(sections | std::views::values, [](Section& section) static { std::ranges::stable_sort(section.rows, Text_less{}, &Section::Entry::key); });
    }

    auto operator[](std::string_view name) const [[clang::lifetimebound]] -> const Section& {
        static constexpr Section empty{};
        const auto found = sections.find(name);
        return found == sections.end() ? empty : found->second;
    }

    auto lists(std::string_view name) const -> bool { return sections.contains(name) && (*this)["contents"].holds(name, true); }
};

// --- [VALUES] --------------------------------------------------------------------------

constexpr double color_range = 999.0;
constexpr double centimeters = 100.0;
constexpr std::array sides{Side{.name = "warp", .order = "ends", .heading = "WARP"}, Side{.name = "weft", .order = "picks", .heading = "WEFT"}};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [READING]

auto ground_of(const Weaving_file& file, std::size_t warp, std::size_t weft) -> glz::generic {
    const auto drawn = [](const Section& section, std::size_t threads, std::size_t alone, std::string_view field) static {
        Numbered<std::vector<std::size_t>> kinds;
        std::ranges::for_each(std::views::indices(alone), [&](std::size_t index) { return kinds.number({index + 1U}); });
        glz::generic::array_t lines;
        lines.reserve(threads);
        std::ranges::for_each(std::views::indices(threads), [&](std::size_t index) {
            const auto line = kinds.number(section.counts(index + 1U));
            lines.push_back(json_object(glz::generic::object_t{}, field, static_cast<double>(line + 1U)));
        });
        return std::pair{std::move(kinds.rows), std::move(lines)};
    };
    const auto& weaving = file["weaving"];
    const bool lifted = file.lists("liftplan") && !file.lists("treadling");
    const bool rising = weaving.holds("rising shed");
    auto [columns, threading] = drawn(file["threading"], warp, weaving.count("shafts"), "shaft");
    auto [rows, treadling] = drawn(file[lifted ? "liftplan" : "treadling"], weft, lifted ? 0U : weaving.count("treadles"), "treadle");
    const auto& tieup = file["tieup"];
    const auto treadles = lifted ? std::flat_set<std::size_t>{} : rows | std::views::join | std::ranges::to<std::flat_set<std::size_t>>();
    const auto tied = treadles | std::views::transform([&](std::size_t key) { return std::pair{key, tieup.counts(key)}; }) | std::ranges::to<std::flat_map<std::size_t, std::vector<std::size_t>>>();
    std::vector<std::size_t> marked(std::ranges::fold_left(columns | std::views::join, 0UZ, std::ranges::max) + 1U);
    glz::generic::array_t squares;
    squares.reserve(rows.size());
    std::ranges::for_each(rows, [&](const auto& pressed) {
        const auto mark = squares.size() + 1U;
        std::ranges::for_each(pressed, [&](const std::size_t& key) {
            const auto lifts = lifted ? data::outcomes::borrowed(&key, 1UZ) : std::span{*data::outcomes::find(tied, key)};
            std::ranges::for_each(lifts, [&](std::size_t shaft) { std::ranges::fill(data::outcomes::at(std::span{marked}, shaft), mark); });
        });
        const auto up = [&](std::size_t shaft) { return marked[shaft] == mark; };
        squares.emplace_back(columns | std::views::transform([&](const auto& shafts) { return std::ranges::any_of(shafts, up) == rising ? 'x' : '.'; }) | std::ranges::to<std::string>());
    });
    auto pattern = json_object(glz::generic::object_t{}, "base", "squared", "columns", static_cast<double>(columns.size()), "squares", std::move(squares));
    return json_object(std::move(pattern), "threading", std::move(threading), "treadling", std::move(treadling));
}

auto strands_of(const Weaving_file& file, const Side& side, std::size_t threads) -> std::vector<Strand<std::size_t>> {
    const auto& own = file[side.name];
    const auto unit = own.stated("units");
    const auto uses = [&](std::string_view name) { return std::ranges::starts_with(unit, name, {}, lower); };
    const double meters = uses("inch") ? 0.0254 : uses("deci") ? 0.0254 / 720.0 : 1.0 / centimeters;
    const auto& colors = file[std::format("{} colors", side.name)];
    const auto& spacings = file[std::format("{} spacing", side.name)];
    const auto& thicknesses = file[std::format("{} thickness", side.name)];
    const auto color = own.number("color");
    const auto thickness = own.number("thickness");
    const auto spacing = own.number("spacing", thickness);
    return std::views::indices(threads) | std::views::transform([&](std::size_t index) {
        const auto key = std::to_string(index + 1U);
        const auto dye = static_cast<std::size_t>(std::max(colors.number(key, color), 0.0));
        return Strand<std::size_t>{.color = dye, .spacing = spacings.number(key, spacing) * meters, .thickness = thicknesses.number(key, thickness) * meters};
    }) | std::ranges::to<std::vector>();
}

}

auto is_weaving_file(std::string_view text) -> bool {
    static constexpr std::string_view heading{"[wif]"};
    return std::ranges::any_of(text | std::views::split('\n'), [](const auto& row) static { return std::ranges::starts_with(trimmed(std::string_view{row}), heading, {}, lower); });
}

auto weave_of(std::string_view text, const std::optional<glz::generic>& standing) -> std::expected<glz::generic, Refusal> {
    const Weaving_file file{text};
    const auto warp = file[sides[0].name].count("threads");
    const auto weft = file[sides[1].name].count("threads");
    std::array<double, 2U> bounds{};
    const bool ranged = std::ranges::copy(numbers_in(file["color palette"].stated("range")) | std::views::take(std::ssize(bounds)), bounds.begin()).out == bounds.end();
    const auto [least, most] = ranged ? bounds : std::array{0.0, 255.0};
    const auto weave = [&] {
        const std::array strands{strands_of(file, sides[0], warp), strands_of(file, sides[1], weft)};
        const std::array usual{strands[0].front(), strands[1].front()};
        const auto& color_table = file["color table"];
        const auto color_of = [&](std::size_t index) {
            std::array<double, 4U> lanes{};
            const auto copied = std::ranges::copy(numbers_in(color_table.stated(std::to_string(index))) | std::views::take(std::ssize(lanes)), lanes.begin());
            return copied.out == std::prev(lanes.end()) ? std::optional{std::pair{index, std::array{lanes[0], lanes[1], lanes[2]}}} : std::nullopt;
        };
        const auto indices = strands | std::views::join | std::views::transform(&Strand<std::size_t>::color) | std::ranges::to<std::flat_set<std::size_t>>();
        const auto colors = indices | std::views::transform(color_of) | std::views::join | std::ranges::to<std::flat_map<std::size_t, std::array<double, 3U>>>();
        const auto dye_name = [](std::size_t color) static { return std::format("color_{}", color); };
        const auto stated = [](double length) static { return length > 0.0 ? std::optional{glz::generic(length)} : std::nullopt; };
        const auto spun = [&](std::size_t side, double thickness) {
            const auto held = standing.and_then([side](const glz::generic& existing [[clang::lifetimebound]]) { return member(existing, sides[side].name); })
                                  .and_then([](const glz::generic& yarns [[clang::lifetimebound]]) static { return member(yarns, "yarn"); });
            return json_object(held && held->is_object() ? *held : json_object(glz::generic::object_t{}, "base", "cable_cotton"), "diameter", stated(thickness));
        };
        std::map<std::string, std::pair<std::size_t, double>> kinds;
        const auto wound = [&](std::size_t side) {
            const auto yarn_for = [&](double thickness) {
                const auto entry = kinds.try_emplace(std::format("{}_{:.0f}_um", sides[side].name, thickness * 1.0e6), side, thickness).first;
                return glz::generic(entry->first);
            };
            glz::generic::array_t runs;
            std::ranges::for_each(strands[side] | std::views::chunk_by(std::equal_to{}), [&](const auto& same) {
                const auto& own = same.front();
                const auto count = static_cast<double>(std::ranges::distance(same));
                auto dye = colors.contains(own.color) ? std::optional{glz::generic(dye_name(own.color))} : std::nullopt;
                auto yarn = std::is_neq(own.thickness <=> usual[side].thickness) ? std::optional{yarn_for(own.thickness)} : std::nullopt;
                const auto pitch = std::is_neq(own.spacing <=> usual[side].spacing) ? std::optional{glz::generic(own.spacing)} : std::nullopt;
                runs.push_back(json_object(glz::generic::object_t{}, "count", count, "dye", std::move(dye), "yarn", std::move(yarn), "pitch", pitch));
            });
            return json_object(glz::generic::object_t{}, "runs", std::move(runs), "mirrored", 0.0);
        };
        const auto system = [&](std::size_t side) {
            const auto& own = usual[side];
            auto yarn = standing ? json_object(glz::generic::object_t{}, "diameter", stated(own.thickness)) : spun(side, own.thickness > 0.0 ? own.thickness : own.spacing);
            return json_object(glz::generic::object_t{}, "yarn", std::move(yarn), "pitch", stated(own.spacing));
        };
        auto ends = wound(0U);
        auto picks = wound(1U);
        auto creel = json_array(kinds, [&](const auto& row) {
            const auto& [side, thickness] = row.second;
            return json_object(glz::generic::object_t{}, "name", row.first, "yarn", spun(side, thickness), "pitch", usual[side].spacing, "crimp", 0.5, "compression", 0.3);
        });
        const auto level = [&](double lane) { return glz::generic(double{shading_srgb_decoded(static_cast<float>(std::clamp((lane - least) / (most - least), 0.0, 1.0)))}); };
        auto dyes = json_array(colors, [&](const auto& row) { return json_object(glz::generic::object_t{}, "name", dye_name(row.first), "color", json_array(row.second, level)); });
        auto yarns = json_object(glz::generic::object_t{}, sides[0].name, system(0U), sides[1].name, system(1U), "creel", std::move(creel));
        auto orders = json_object(std::move(yarns), sides[0].order, std::move(ends), sides[1].order, std::move(picks));
        auto woven = json_object(std::move(orders), "dyes", std::move(dyes), "ground", ground_of(file, warp, weft));
        return standing ? std::move(woven) : json_object(std::move(woven), "stage", "material_weave", "base", "canvas", "source", text_json(file["text"].stated("title")));
    };
    return warp == 0U || weft == 0U ? refused(material_refusal_malformed, {}, "is a weaving file without its warp, weft, threading or treadling")
           : most <= least          ? refused(material_refusal_malformed, {}, "is a weaving file whose palette spans no range")
                                    : std::expected<glz::generic, Refusal>{weave()};
}

// --- [WRITING]

namespace {

auto held_number(const glz::generic& of, std::string_view key) -> double {
    const auto stated = member(of, key);
    return stated && stated->is_object() ? number_in(*stated, "value") : as<double>(stated).value_or(0.0);
}

auto entry_in(const glz::generic& of, std::string_view key, std::span<const glz::generic> list [[clang::lifetimebound]]) -> std::optional<const glz::generic&> {
    const auto name = text_in(of, key);
    const auto named = [](const glz::generic& row [[clang::lifetimebound]]) static { return text_in(row, "name"); };
    return name.empty() ? data::outcomes::at(list, static_cast<std::size_t>(std::max(held_number(of, key), 0.0)) - 1U) : data::outcomes::find(list, name, named);
}

auto strands_of(const glz::generic& weave, const Side& side) -> std::vector<Strand<std::array<double, 3U>>> {
    const auto usual = member(weave, side.name);
    const auto order = member(weave, side.order);
    const auto creel = rows_in(weave, "creel");
    const auto dyes = rows_in(weave, "dyes");
    const auto stated = order ? rows_in(*order, "runs") : std::span<const glz::generic>{};
    const auto mirrored = order && held_number(*order, "mirrored") > 0.0;
    const auto back = stated | std::views::reverse | std::views::take(mirrored ? std::ssize(stated) : 0);
    const auto strand = [&](const glz::generic& row) {
        const auto yarns = entry_in(row, "yarn", creel).or_else([&] { return usual; });
        const auto yarn = yarns.and_then([](const glz::generic& held [[clang::lifetimebound]]) static { return member(held, "yarn"); });
        const auto dye = entry_in(row, "dye", dyes).or_else([&] { return yarn; });
        const auto color = dye ? rows_in(*dye, "color") : std::span<const glz::generic>{};
        const auto pitch = held_number(row, "pitch");
        const auto spacing = pitch > 0.0 ? pitch : yarns ? held_number(*yarns, "pitch") : 0.0;
        Strand<std::array<double, 3U>> made{.spacing = spacing, .thickness = yarn ? held_number(*yarn, "diameter") : 0.0};
        std::ranges::transform(color | std::views::take(std::ssize(made.color)), made.color.begin(), [](const glz::generic& lane) static { return lane.is_number() ? lane.get_number() : 0.0; });
        return made;
    };

    struct Winding {
        std::vector<Strand<std::array<double, 3U>>> strands;
        double gap{};
    };

    auto wound = std::ranges::fold_left(std::views::concat(stated, back), Winding{}, [&](Winding held, const glz::generic& row) {
        const auto own = strand(row);
        const auto count = static_cast<std::size_t>(std::max(held_number(row, "count"), 0.0));
        const auto first = held.strands.size();
        held.strands.insert(held.strands.end(), count, own);
        std::ranges::for_each(data::outcomes::at(std::span{held.strands}, first), [&](auto& next) { next.spacing += std::exchange(held.gap, 0.0); });
        held.gap += count == 0U ? own.spacing : 0.0;
        return held;
    });
    std::ranges::for_each(wound.strands | std::views::take(1), [&](auto& first) { first.spacing += wound.gap; });
    return stated.empty() ? std::vector(mirrored ? 2UZ : 1UZ, strand(glz::generic{})) : std::move(wound.strands);
}

}

auto weaving_file(const glz::generic& weave, const std::string& place) -> std::expected<std::string, Refusal> {
    const auto drawn = member(weave, "ground");
    const auto write = [&](const glz::generic& ground, const auto& wound) {
        const auto letters = rows_in(ground, "letters");
        const auto squares = rows_in(ground, "squares");
        const auto columns = std::max(static_cast<std::size_t>(held_number(ground, "columns")), 1UZ);
        const auto rows = std::max(squares.size() / columns, 1UZ);
        const auto sequence = [&](std::string_view key, std::string_view field [[clang::lifetimebound]], std::size_t count) {
            const auto entries = rows_in(ground, key);
            return std::views::indices(entries.empty() ? count : entries.size())
                   | std::views::transform([entries, field](std::size_t index) { return entries.empty() ? index + 1U : static_cast<std::size_t>(std::max(held_number(entries[index], field), 1.0)); });
        };
        const auto threading = sequence("threading", "shaft", columns);
        const auto treadling = sequence("treadling", "treadle", rows);
        const auto together = [](std::size_t lines, std::size_t threads) static {
            const auto common = std::lcm(lines, threads);
            return common <= std::size_t{field_rows_limit} ? common : lines;
        };
        const std::array threads{together(threading.size(), wound[0].size()), together(treadling.size(), wound[1].size())};
        Numbered<std::array<double, 3U>> palette;
        std::ranges::for_each(wound | std::views::join, [&](const auto& own) { return palette.number(own.color); });
        const auto color_of = [&](const auto& color) { return *data::outcomes::find(palette.indices, color) + 1U; };
        const auto encode = [](double level) static { return std::lround(double{shading_srgb_encoded(static_cast<float>(std::clamp(level, 0.0, 1.0)))} * color_range); };
        const auto length = [](double meters) static { return std::format("{:.6g}", meters * centimeters); };
        std::string contents{"[WIF]\nVersion=1.1\nDate=April 20, 1997\nDevelopers=wif@mhsoft.com\nSource Program=Materials\n\n[CONTENTS]\n"};
        std::string body;
        const auto out = std::back_inserter(body);
        const auto section = [&](std::string_view name) {
            std::format_to(std::back_inserter(contents), "{}=yes\n", name);
            std::format_to(out, "\n[{}]\n", name);
        };
        const auto table = [&](std::string_view name, std::size_t count, auto emit) {
            section(name);
            std::ranges::for_each(std::views::indices(count), [&](std::size_t index) {
                std::format_to(out, "{}=", index + 1U);
                emit(index);
                body.push_back('\n');
            });
        };
        const auto repeated = [&](std::string_view name, std::size_t side, const auto& entries) {
            table(name, threads[side], [&](std::size_t index) { std::format_to(out, "{}", entries[static_cast<std::ptrdiff_t>(index % entries.size())]); });
        };
        section("COLOR PALETTE");
        std::format_to(out, "Entries={}\nRange=0,{:.0f}\n", palette.rows.size(), color_range);
        section("WEAVING");
        std::format_to(out, "Shafts={}\nTreadles={}\nRising Shed=yes\n", columns, rows);
        std::ranges::for_each(std::views::indices(sides.size()), [&](std::size_t side) {
            const auto& own = wound[side].front();
            section(sides[side].heading);
            std::format_to(out, "Threads={}\nColor={}\nUnits=Centimeters\nSpacing={}\nThickness={}\n", threads[side], color_of(own.color), length(own.spacing), length(own.thickness));
        });
        table("COLOR TABLE", palette.rows.size(), [&](std::size_t index) {
            const auto& [red, green, blue] = palette.rows[index];
            std::format_to(out, "{},{},{}", encode(red), encode(green), encode(blue));
        });
        repeated("THREADING", 0U, threading);
        table("TIEUP", rows, [&](std::size_t row) {
            const auto raised = [&](std::size_t shaft) {
                const auto square = data::outcomes::at(squares, row * columns + shaft);
                const auto letter = square.and_then([&](const glz::generic& held) { return entry_in(held, "letter", letters); });
                return letter && held_number(*letter, "raised") > 0.0;
            };
            const auto first = body.size();
            std::ranges::for_each(std::views::indices(columns) | std::views::filter(raised), [&](std::size_t shaft) { std::format_to(out, "{}{}", body.size() == first ? "" : ",", shaft + 1U); });
        });
        repeated("TREADLING", 1U, treadling);
        std::ranges::for_each(std::views::indices(sides.size()), [&](std::size_t side) {
            const auto column = [&](std::string_view kind, auto field, auto show, auto changed) {
                const auto values = wound[side] | std::views::transform(field);
                const auto first = values.front();
                const auto stated = show(first);
                const auto differs = [&](const auto& value) { return changed(value, first) && show(value) != stated; };
                const auto title = std::ranges::any_of(values, differs) ? std::optional{std::format("{} {}", sides[side].heading, kind)} : std::nullopt;
                std::ranges::for_each(title, [&](const auto& name) { repeated(name, side, values | std::views::transform(show)); });
            };
            const auto varies = [](double left, double right) static { return std::is_neq(left <=> right) || std::signbit(left) != std::signbit(right); };
            column("COLORS", &Strand<std::array<double, 3U>>::color, color_of, [](const auto& left, const auto& right) static { return std::is_neq(left <=> right); });
            column("SPACING", &Strand<std::array<double, 3U>>::spacing, length, varies);
            column("THICKNESS", &Strand<std::array<double, 3U>>::thickness, length, varies);
        });
        return std::move(contents) + std::move(body);
    };
    const auto wind = [&](const glz::generic& ground) {
        const std::array wound{strands_of(weave, sides[0]), strands_of(weave, sides[1])};
        return std::ranges::any_of(wound, std::ranges::empty) ? refused(material_refusal_unfit, place, "winds no ends or no picks") : std::expected<std::string, Refusal>{write(ground, wound)};
    };
    return !drawn || std::ranges::any_of(sides, [&](const Side& side) { return !member(weave, side.name); })
               ? refused(material_refusal_unfit, place, "is no weave, which states a warp, a weft and a ground")
               : wind(*drawn);
}

}

#pragma clang assume_nonnull end
