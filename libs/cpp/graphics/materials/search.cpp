#include "search.h"

#include <glaze/core/common.hpp>
#include <glaze/core/meta.hpp>
#include <glaze/json/generic_fwd.hpp>
#include <glaze/json/read.hpp>
#include <glaze/json/write.hpp>
#include <utf8proc.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <compare>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <functional>
#include <iterator>
#include <limits>
#include <map>
#include <memory>
#include <optional>
#include <ranges>
#include <set>
#include <span>
#include <string>
#include <string_view>
#include <tuple>
#include <utility>
#include <vector>

#include "catalog.hxx"
#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/vectors.h"
#include "graphics/imaging/analysis/appearance.h"
#include "graphics/materials/wood/log.h"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/queue.h"
#include "library.h"
#include "records.hxx"
#include "stage.h"

using data::outcomes::borrowed;
using data::outcomes::find;
using data::outcomes::iterate;
using graphics::scheduling::Cause;
using graphics::scheduling::contain;
using graphics::scheduling::failure;

// --- [TYPES] ---------------------------------------------------------------------------

namespace graphics::materials {
namespace {

struct Search_index {
    struct Text {
        material_answer_kind kind;
        std::string shown;
        std::string place;
        std::vector<std::uint32_t> words;
        const char* _Nullable preset{};
    };

    struct Member {
        const Definition* _Nullable part;
        std::array<Text, 2U> texts;
    };

    struct Pattern {
        glz::generic edit;
        bool whole{};
        double longest{};
        std::optional<double> proportion{};
    };

    struct Own_step {
        const Definition* stage;
        decltype(Catalog::chains)::const_iterator chain;
        std::size_t index{};
        std::optional<double> proportion{};
    };

    struct Look {
        std::string title;
        std::string laying{};
        std::string design{};
        std::string family{};
        material_role role{material_role_substance};
        float width{};
        const Definition* _Nullable stage{};
        const char* _Nullable record{};
        const char* _Nullable preset{};
        const char* _Nullable source{};
        std::size_t entry{};
        std::size_t own{};
        std::optional<std::size_t> body{};
        std::optional<Pattern> pattern{};
        std::vector<Own_step> steps{};
        std::vector<Text> texts;
    };

    std::shared_ptr<const Catalog> catalog;
    std::map<const Definition*, std::vector<Member>> members;
    std::vector<Look> looks;
    std::set<std::string> general;
    std::set<std::uint32_t> bodies;
    std::vector<std::u32string> vocabulary;
};

struct Search_result {
    struct Answer {
        float worth{};
        float closeness{};
        material_answer_kind kind{material_answer_kind_none};
        std::string text{};
        std::string place{};
        const char* _Nullable preset{};
    };

    const Search_index::Look* look;
    std::vector<Answer> answers{};
    std::vector<float> named{};
    std::string design{};
    float score{};
    std::optional<double> distance{};
};

struct Search_term {
    std::string text;
    double weight;
};

}
}

struct material_search {
    std::shared_ptr<const graphics::materials::Search_index> index;
};

struct material_matches {
    material_matches(std::shared_ptr<const graphics::materials::Search_index> searched, std::vector<graphics::materials::Search_result> ranked, std::vector<graphics::materials::Search_term> weighed)
        : index{std::move(searched)}, results{std::move(ranked)}, terms{std::move(weighed)} {}

    material_matches(material_matches&&) = delete;

    std::shared_ptr<const graphics::materials::Search_index> index;
    std::vector<graphics::materials::Search_result> results;
    std::vector<graphics::materials::Search_term> terms;
    std::vector<material_word> words{terms | std::views::transform([](const graphics::materials::Search_term& term) static {
        return material_word{.text = term.text.c_str(), .weight = term.weight};
    }) | std::ranges::to<std::vector>()};
    std::vector<std::vector<material_answer>> answers{results | std::views::transform([](const graphics::materials::Search_result& result) static {
        return result.answers | std::views::transform([](const graphics::materials::Search_result::Answer& answer) static {
            return material_answer{.text = answer.text.c_str(), .place = answer.place.c_str(), .closeness = answer.closeness, .worth = answer.worth, .kind = answer.kind, .reserved = 0U};
        }) | std::ranges::to<std::vector>();
    }) | std::ranges::to<std::vector>()};
    std::vector<material_search_match> matches{
        std::views::zip_transform(
            [](const graphics::materials::Search_result& result, const std::vector<material_answer>& held) static {
                const auto& look = *result.look;
                const auto& design = result.design.empty() ? look.design : result.design;
                return material_search_match{
                    .title = look.title.c_str(),
                    .text = design.empty() ? nullptr : design.c_str(),
                    .record = look.record,
                    .preset = look.preset,
                    .source = look.source,
                    .answers = held.data(),
                    .entry = look.entry,
                    .width = look.width,
                    .score = result.score,
                    .distance = static_cast<float>(result.distance.value_or(-1.0)),
                    .reserved = 0U,
                };
            },
            results,
            answers)
        | std::ranges::to<std::vector>()
    };
};

namespace graphics::materials {
namespace {

struct Word {
    std::u32string letters;
    std::vector<float> near;
    std::vector<float> joined;
    bool counts;
};

struct Query {
    std::vector<Word> words;
    std::vector<bool> touched;
};

struct Reading {
    std::vector<float> closeness;
    float covered;
};

struct Run {
    std::u32string_view rest;
    std::size_t end;
};

struct Laid {
    glz::generic::object_t design;
    std::vector<std::string> places;
    std::size_t led{};
};

struct Chosen_layer {
    std::size_t word;
    std::reference_wrapper<const Search_result> layer;
};

struct Offered {
    std::vector<std::reference_wrapper<const Search_result>> layers;
    std::vector<std::reference_wrapper<const Search_result>> bodies;
};

struct Ranking {
    std::vector<Search_result> results;
    std::vector<double> weights;
};

class Lexicon {
public:
    auto numbers(std::string_view text) -> std::vector<std::uint32_t>;

    auto text(material_answer_kind kind, std::string shown, std::string place = {}, std::optional<const material_preset&> preset = {}) -> Search_index::Text {
        auto words = numbers(shown);
        return {.kind = kind, .shown = std::move(shown), .place = std::move(place), .words = std::move(words), .preset = preset ? preset->name : nullptr};
    }

    auto words() const -> std::vector<std::u32string> {
        std::vector<std::u32string> held(known_.size());
        std::ranges::for_each(known_, [&](const auto& row) { held[row.second] = row.first; });
        return held;
    }

private:
    std::map<std::u32string, std::uint32_t> known_{};
};

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto whole_text = 0.7F;
constexpr auto one_control = 1.3F;
constexpr auto one_level = 0.95F;
constexpr auto found_well = 0.5F;
constexpr auto names_it = 0.85F;
constexpr auto another_ending = 0.9F;
constexpr auto thing_as_layer = 0.9F;
constexpr auto turned_unit = 2.0;
constexpr auto close_proportion = 0.05;

constexpr std::array<std::u32string_view, 10U> endings{U"s", U"es", U"d", U"ed", U"r", U"er", U"n", U"en", U"y", U"ing"};
constexpr std::array<std::u32string_view, 8U> exchanged_endings{U"e", U"s", U"es", U"ed", U"er", U"en", U"y", U"ing"};
constexpr std::array<std::u32string_view, 10U> joining_words{U"a", U"an", U"and", U"for", U"in", U"of", U"on", U"the", U"to", U"with"};
constexpr std::array spellings{
    std::pair{U'\'', U'\u200C'},
    std::pair{U'`', U'\u200C'},
    std::pair{U'\u02BC', U'\u200C'},
    std::pair{U'\u02BE', U'\u200C'},
    std::pair{U'\u02BF', U'\u200C'},
    std::pair{U'\u2018', U'\u200C'},
    std::pair{U'\u2019', U'\u200C'},
    std::pair{U'\u0640', U'\u200C'},
    std::pair{U'\u0629', U'\u0647'},
    std::pair{U'\u0643', U'\u06A9'},
    std::pair{U'\u0649', U'\u06CC'},
    std::pair{U'\u064A', U'\u06CC'}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WORDS]

auto letters_of(std::string_view text) -> std::expected<std::vector<utf8proc_int32_t>, scheduling::Failure> {
    constexpr auto options = std::uint32_t{UTF8PROC_DECOMPOSE} | std::uint32_t{UTF8PROC_COMPAT} | std::uint32_t{UTF8PROC_CASEFOLD} | std::uint32_t{UTF8PROC_STRIPMARK} | std::uint32_t{UTF8PROC_IGNORE};
    constexpr auto spelled = [](utf8proc_int32_t point, void* _Nullable) static {
        const auto* const found = std::ranges::find(spellings, static_cast<char32_t>(point), [](const auto& row) static { return row.first; });
        return found != spellings.end() ? static_cast<utf8proc_int32_t>(found->second) : point;
    };
    const auto bytes = text | std::ranges::to<std::vector<utf8proc_uint8_t>>();
    const auto folded = [&](std::span<utf8proc_int32_t> into) { return utf8proc_decompose_custom(bytes.data(), std::ssize(bytes), into.data(), std::ssize(into), options, spelled, nullptr); };
    const auto count = folded({});
    const auto filled = [&] {
        std::vector<utf8proc_int32_t> points(static_cast<std::size_t>(count));
        points.resize(static_cast<std::size_t>(std::max(folded(points), utf8proc_ssize_t{})));
        return points;
    };
    return count < 0 ? failure(Cause::invalid, std::format("the text cannot be read: {}", utf8proc_errmsg(count))) : std::expected<std::vector<utf8proc_int32_t>, scheduling::Failure>{filled()};
}

auto spells(utf8proc_int32_t point) -> bool {
    const auto category = utf8proc_category(point);
    return (category >= UTF8PROC_CATEGORY_LU && category <= UTF8PROC_CATEGORY_LO) || (category >= UTF8PROC_CATEGORY_ND && category <= UTF8PROC_CATEGORY_NO);
}

auto is_space(utf8proc_int32_t point) -> bool {
    const auto category = utf8proc_category(point);
    return (category >= UTF8PROC_CATEGORY_ZS && category <= UTF8PROC_CATEGORY_ZP) || category == UTF8PROC_CATEGORY_CC;
}

auto runs_of(std::vector<utf8proc_int32_t> letters, auto belongs) -> std::vector<std::u32string> {
    return std::move(letters) | std::views::chunk_by([=](utf8proc_int32_t one, utf8proc_int32_t next) { return belongs(one) == belongs(next); }) | std::views::filter([=](const auto& run) {
        return belongs(run.front());
    }) | std::views::transform([](const auto& run) static {
        return run | std::views::filter(spells) | std::views::transform([](utf8proc_int32_t point) static { return static_cast<char32_t>(point); }) | std::ranges::to<std::u32string>();
    }) | std::ranges::to<std::vector>();
}

auto written(std::u32string_view word) -> std::string {
    return std::ranges::fold_left(word, std::string{}, [](std::string held, char32_t point) static {
        std::array<utf8proc_uint8_t, 4U> bytes{};
        const auto size = utf8proc_encode_char(static_cast<utf8proc_int32_t>(point), bytes.data());
        held.append_range(bytes | std::views::take(size));
        return held;
    });
}

auto Lexicon::numbers(std::string_view text) -> std::vector<std::uint32_t> {
    std::vector<std::uint32_t> made{};
    std::ranges::for_each(runs_of(letters_of(text).value_or(std::vector<utf8proc_int32_t>{}), spells),
        [&](const std::u32string& word) { made.push_back(known_.try_emplace(word, static_cast<std::uint32_t>(known_.size())).first->second); });
    return made;
}

// --- [CLOSENESS]

auto shared_letters(std::u32string_view one, std::u32string_view other) -> std::size_t { return static_cast<std::size_t>(std::ranges::mismatch(one, other).in1 - one.begin()); }

auto inflects(std::u32string_view one, std::u32string_view other, char32_t last) -> bool {
    const auto single = [=](std::u32string_view rest [[clang::lifetimebound]]) { return rest.size() > 1U && rest.starts_with(last) ? rest.substr(1U) : rest; };
    const auto mine = single(one);
    const auto theirs = single(other);
    const bool plural = (mine == U"e" && theirs == U"s") || (mine == U"s" && theirs == U"e");
    return mine.empty()     ? std::ranges::contains(endings, theirs)
           : theirs.empty() ? std::ranges::contains(endings, mine)
                            : !plural && std::ranges::contains(exchanged_endings, mine) && std::ranges::contains(exchanged_endings, theirs);
}

auto is_slip(std::u32string_view one, std::u32string_view other) -> bool {
    const auto ahead = shared_letters(one, other);
    const auto mine = one.substr(ahead);
    const auto theirs = other.substr(ahead);
    const auto back = mine | std::views::reverse;
    const auto other_back = theirs | std::views::reverse;
    const auto behind = static_cast<std::size_t>(std::ranges::mismatch(back, other_back).in1 - back.begin());
    return std::max(mine.size(), theirs.size()) - behind <= 1U || (mine.size() == behind + 2U && theirs.size() == behind + 2U && mine[0U] == theirs[1U] && mine[1U] == theirs[0U]);
}

auto closeness(std::u32string_view word, std::u32string_view held, bool slips) -> float {
    constexpr auto root = 3UZ;
    constexpr auto spelled = 4UZ;
    const auto shared = shared_letters(word, held);
    const auto share = static_cast<float>(word.size()) / static_cast<float>(held.size());
    return word == held                                                                              ? 1.0F
           : shared >= root && inflects(word.substr(shared), held.substr(shared), word[shared - 1U]) ? another_ending
           : shared == word.size()                                                                   ? 0.5F + 0.4F * share
           : word.size() >= spelled && held.ends_with(word)                                          ? 0.2F + 0.5F * share
           : slips && word.size() >= spelled && word.front() == held.front() && is_slip(word, held)  ? 0.6F
                                                                                                     : 0.0F;
}

auto weight_of(material_answer_kind kind) -> float {
    switch (kind) {
    case material_answer_kind_none:
        return 0.0F;
    case material_answer_kind_name:
        return 1.0F;
    case material_answer_kind_look:
        return 0.85F;
    case material_answer_kind_layer:
        return 0.8F;
    case material_answer_kind_control:
        return 0.65F;
    case material_answer_kind_source:
        return 0.3F;
    case material_answer_kind_meaning:
        return 0.2F;
    }
    __builtin_verbose_trap("material_answer_kind", "the kind is no enumerator");
}

// --- [INDEX]

auto part_at(const Definition& stage [[clang::lifetimebound]], std::string_view place) -> std::optional<const Definition&> {
    return std::ranges::fold_left(place | std::views::split('.'), std::optional<const Definition&>{stage}, [](std::optional<const Definition&> held, const auto& step) static {
        const std::string_view token{step};
        return held.and_then([&](const Definition& around) { return around.index(token.substr(0U, token.find('['))).and_then([&](std::size_t index) { return borrowed(around.parts[index]); }); });
    });
}

auto title_at(const Definition& stage, std::string_view place, std::string_view preset) -> std::string {
    const auto look = part_at(stage, place).and_then([&](const Definition& held [[clang::lifetimebound]]) { return held.preset(preset); });
    return look ? std::string{look->title} : std::string{preset};
}

auto members_of(Lexicon& lexicon, const Definition& stage) -> std::vector<Search_index::Member> {
    return std::views::zip(stage.parameters, stage.parts) | std::views::filter([](const auto& row) static {
        return (std::get<0U>(row).flags & material_parameter_flags_supplied) == 0U;
    }) | std::views::transform([&](const auto& row) {
        const auto& [parameter, part] = row;
        const auto place = std::format("{}{}", parameter.name, parameter.count > 0U || parameter.kind == material_parameter_kind_rows ? "[0]" : "");
        return Search_index::Member{
            .part = part,
            .texts{lexicon.text(material_answer_kind_control, parameter.title, place), lexicon.text(material_answer_kind_meaning, parameter.meaning, place)},
        };
    }) | std::ranges::to<std::vector>();
}

auto names_of(Lexicon& lexicon, const auto& held) -> std::vector<Search_index::Text> {
    return borrowed(held.synonyms, held.synonym_count) | std::views::transform([&](const char* word) { return lexicon.text(material_answer_kind_name, word); }) | std::ranges::to<std::vector>();
}

auto source_of(Lexicon& lexicon, const auto& held) -> std::vector<Search_index::Text> {
    return held.source != nullptr ? std::vector{lexicon.text(material_answer_kind_source, std::string{text_of(held.source)})} : std::vector<Search_index::Text>{};
}

auto look_of(Lexicon& lexicon, const Definition& record, const material_stage& stage, const material_preset& preset) -> Search_index::Look {
    const auto laying = std::format(R"({{ "stage": "{}", "base": "{}" }})", stage.name, preset.name);
    std::vector<Search_index::Text> texts{lexicon.text(material_answer_kind_name, preset.title)};
    texts.append_range(names_of(lexicon, preset));
    const auto own = texts.size();
    texts.push_back(lexicon.text(material_answer_kind_name, std::format("{} {}", preset.title, stage.title)));
    texts.push_back(lexicon.text(material_answer_kind_name, stage.title));
    texts.append_range(names_of(lexicon, stage));
    texts.append_range(borrowed(preset.node->entries, preset.node->entry_count) | std::views::filter([](const material_entry& entry) static {
        return !std::string_view{entry.place}.empty();
    }) | std::views::transform([&](const material_entry& entry) {
        const auto place = std::format("formed[0].{}", entry.place);
        const std::array<std::string, 2U> titles{entry.base != nullptr ? title_at(record, entry.place, text_of(entry.base)) : std::string{}, std::string{text_of(entry.name)}};
        return titles | std::views::filter([](const std::string& title) static { return !title.empty(); }) | std::views::transform([&](const std::string& title) {
            return lexicon.text(material_answer_kind_look, title, place);
        }) | std::ranges::to<std::vector>();
    }) | std::views::join);
    constexpr std::array<std::string_view, 2U> figures{"grain", "defects.stain"};
    std::ranges::for_each(figures | std::views::take(record.name == glz::name_v<material_log> ? figures.size() : 0UZ), [&](std::string_view place) {
        std::ranges::for_each(part_at(record, place), [&](const Definition& part) {
            texts.append_range(part.presets | std::views::transform([&](const material_preset& figure) {
                return lexicon.text(material_answer_kind_layer, figure.title, std::format("formed[0].{}", place), figure);
            }));
        });
    });
    texts.append_range(source_of(lexicon, preset));
    return {
        .title = preset.title,
        .laying = laying,
        .design = std::format(R"({{ "formed": [{}] }})", laying),
        .family = std::string_view{preset.family}.empty() ? stage.family : preset.family,
        .role = stage.role,
        .width = stage.width,
        .stage = &record,
        .record = stage.name,
        .preset = preset.name,
        .source = preset.source,
        .own = own,
        .texts = std::move(texts),
    };
}

auto look_of(Lexicon& lexicon, const material_chain& chain) -> Search_index::Look {
    std::vector<Search_index::Text> texts{lexicon.text(material_answer_kind_name, chain.title)};
    texts.append_range(names_of(lexicon, chain));
    const auto own = texts.size();
    texts.append_range(source_of(lexicon, chain));
    return {
        .title = chain.title,
        .laying = std::format(R"({{ "chain": "{}" }})", chain.name),
        .design = chain.text,
        .family = chain.family,
        .role = chain.role,
        .width = chain.width,
        .record = chain.name,
        .source = chain.source,
        .own = own,
        .texts = std::move(texts),
    };
}

auto look_of(Lexicon& lexicon, const material_search_entry& entry, std::size_t number) -> Search_index::Look {
    std::vector<Search_index::Text> texts{lexicon.text(material_answer_kind_name, entry.name)};
    texts.append_range(borrowed(entry.terms, entry.term_count) | std::views::transform([&](const char* term) { return lexicon.text(material_answer_kind_name, term); }));
    return {
        .title = entry.name,
        .design = std::string{text_of(entry.text)},
        .entry = number,
        .texts = std::move(texts),
    };
}

auto is_matter(const Search_index::Look& look) -> bool { return look.role == material_role_substance && look.stage != nullptr; }

auto body_of(const Search_index::Look& look, std::span<const Search_index::Look> looks, std::span<const std::u32string> vocabulary) -> std::optional<std::size_t> {
    struct Spoken {
        std::size_t body;
        std::size_t early;
        std::size_t letters{};
        std::size_t ends{};
    };

    const auto says = [&](std::uint32_t said, std::uint32_t asked) { return closeness(vocabulary[said], vocabulary[asked], false) >= another_ending; };
    const auto spoken_of = [&](std::size_t place, std::size_t body) {
        const auto& said = look.texts[place].words;
        return std::ranges::fold_left(looks[body].texts | std::views::take(looks[body].own), Spoken{.body = body, .early = look.own - place}, [&](Spoken held, const Search_index::Text& called) {
            const bool whole = std::ranges::all_of(called.words, [&](std::uint32_t asked) { return std::ranges::any_of(said, [&](std::uint32_t word) { return says(word, asked); }); });
            const auto letters = std::ranges::fold_left(called.words, 0UZ, [&](std::size_t sum, std::uint32_t word) { return sum + vocabulary[word].size(); });
            const auto longer = [&] {
                const bool ends = std::ranges::any_of(called.words, [&](std::uint32_t asked) { return says(said.back(), asked); });
                return Spoken{.body = held.body, .early = held.early, .letters = letters, .ends = ends ? 1UZ : 0UZ};
            };
            return whole && letters > held.letters ? longer() : held;
        });
    };
    const auto bodies =
        std::views::indices(looks.size()) | std::views::filter([&](std::size_t at) { return is_matter(looks[at]) && looks[at].family == look.family; }) | std::ranges::to<std::vector>();
    const auto named = std::views::indices(look.own)
                       | std::views::transform([&](std::size_t place) -> std::optional<Spoken> {
                             const auto heard = bodies | std::views::transform([&](std::size_t body) { return spoken_of(place, body); }) | std::ranges::to<std::vector>();
                             const auto longest = std::ranges::max_element(heard, {}, &Spoken::letters);
                             return longest != heard.end() && longest->letters > 0U ? std::optional{*longest} : std::nullopt;
                         })
                       | std::views::join
                       | std::ranges::to<std::vector>();
    const auto chosen = std::ranges::max_element(named, {}, [&](const Spoken& own) {
        return std::ranges::fold_left(
            named | std::views::filter([&](const Spoken& other) { return other.body == own.body; }), std::tuple{0UZ, 0UZ, 0UZ, 0UZ}, [](const auto& held, const Spoken& next) static {
                const auto& [ends, letters, count, early] = held;
                return std::tuple{ends + next.ends, std::max(letters, next.letters), count + 1UZ, std::max(early, next.early)};
            });
    });
    return chosen != named.end() ? std::optional{chosen->body} : std::nullopt;
}

auto stages_in(const Catalog& catalog, const glz::generic& chain) -> std::vector<std::string_view> {
    return rows_in(chain, "stages")
           | std::views::transform([&](const glz::generic& step) {
                 const auto laid = find(catalog.chains, text_in(step, "chain"));
                 return laid ? stages_in(catalog, *laid) : std::vector{text_in(step, "stage")};
             })
           | std::views::join
           | std::ranges::to<std::vector>();
}

auto leading_stages(const Catalog& catalog) -> std::set<std::string_view> {
    struct Order {
        std::set<std::string_view> before;
        std::set<std::string_view> after;
    };

    const auto matter = [&](std::string_view stage) {
        const auto held = catalog.record(stage);
        return held && held->role == material_role_substance;
    };
    auto order = std::ranges::fold_left(catalog.chains | std::views::values, Order{}, [&](Order held, const glz::generic& chain) {
        const auto laid = stages_in(catalog, chain);
        const auto first = std::ranges::find_if(laid, matter);
        held.before.insert_range(std::ranges::subrange(first != laid.end() ? laid.begin() : first, first));
        held.after.insert_range(std::ranges::subrange(first, laid.end()));
        return held;
    });
    std::erase_if(order.before, [&](std::string_view stage) { return order.after.contains(stage); });
    return std::move(order.before);
}

// --- [PATTERNS]

auto value_in(const Record& record [[clang::lifetimebound]], std::string_view name) -> std::optional<const Value&> {
    return record.definition->index(name).and_then([&](std::size_t index) { return std::optional<const Value&>{record.values[index]}; });
}

auto parts_in(const Record& record [[clang::lifetimebound]], std::string_view name) -> std::span<const Record> {
    const auto held = value_in(record, name);
    return held ? std::span<const Record>{held->records} : std::span<const Record>{};
}

auto lanes_in(const Record& record, std::string_view name) -> std::array<double, 4U> {
    const auto held = value_in(record, name);
    return held && !held->controls.empty() && held->controls.front().followers.empty() ? held->controls.front().lanes : std::array<double, 4U>{};
}

auto proportion_in(const Record& units) -> std::optional<double> {
    const auto size = lanes_in(units, "size");
    const auto joint = lanes_in(units, "joint");
    return size[0] > 0.0 && size[1] > 0.0 ? std::optional{(size[0] + joint[0]) / (size[1] + joint[1])} : std::nullopt;
}

auto outlines_in(const Record& bond [[clang::lifetimebound]]) -> std::span<const Record> {
    const auto tiling = parts_in(bond, "tiling");
    return tiling.empty() ? tiling : parts_in(tiling.front(), "outlines");
}

auto is_unit(const Record& outline) -> bool {
    const auto stated = parts_in(outline, "corners") | std::views::transform([](const Record& corner) static { return lanes_in(corner, "place"); }) | std::ranges::to<std::vector>();
    const bool straight = std::ranges::all_of(parts_in(outline, "corners"), [](const Record& corner) static { return std::is_eq(lanes_in(corner, "bulge")[0] <=> 0.0); });
    const auto spanned = [&] {
        const auto& low = stated[0];
        const auto& high = stated[1];
        return std::vector{low, std::array{high[0], high[1], low[2], low[3]}, high, std::array{low[0], low[1], high[2], high[3]}};
    };
    const auto corners = stated.size() == 2U ? spanned() : stated;
    const auto area = std::ranges::fold_left(std::views::indices(corners.size()), std::array<double, 3U>{}, [&](const std::array<double, 3U>& held, std::size_t at) {
        const auto& one = corners[at];
        const auto& next = corners[(at + 1U) % corners.size()];
        const auto crossed = [&](std::size_t across, std::size_t up) { return 0.5 * (one[across] * next[up] - next[across] * one[up]); };
        return std::array{held[0] + crossed(0U, 2U), held[1] + crossed(0U, 3U) + crossed(1U, 2U), held[2] + crossed(1U, 3U)};
    });
    const auto near = [](double value, double wanted) static { return std::abs(std::abs(value) - wanted) < close_proportion; };
    return straight && near(area[0], 0.0) && near(area[1], 1.0) && near(area[2], 0.0);
}

auto is_turned(const Record& outline) -> bool {
    return std::ranges::any_of(parts_in(outline, "corners"), [](const Record& corner) static {
        const auto place = lanes_in(corner, "place");
        return std::abs(place[1]) + std::abs(place[2]) > 0.0;
    });
}

auto pattern_of(const Catalog& catalog, const Definition& stage, std::string_view preset) -> std::optional<Search_index::Pattern> {
    const auto taken = [&](const Record& look, const Record& bond) {
        const auto outlines = outlines_in(bond);
        const auto drawings = parts_in(bond, "drawings");
        const auto rise = drawings.empty() ? std::array{0.0, 1.0, 0.0, 0.0} : lanes_in(drawings.front(), "rise");
        const auto shaped = [](const Record& outline) static { return parts_in(outline, "corners").size() > 2U && !is_turned(outline); };
        const auto exact = rise[0] > 0.0 ? std::optional{(1.0 - rise[1]) / rise[0]} : std::ranges::any_of(outlines, shaped) ? proportion_in(look) : std::nullopt;
        const bool keeps = parts_in(bond, "sizes").empty() && std::ranges::all_of(outlines, is_unit) && (rise[0] > 0.0 || std::is_eq(rise[1] <=> 1.0));
        return Search_index::Pattern{
            .edit = json_object(glz::obj{"bond", json_of(Step{.record = bond}), "angle", lanes_in(look, "angle")[0]}),
            .whole = false,
            .longest = !keeps                                     ? std::numeric_limits<double>::infinity()
                       : std::ranges::any_of(outlines, is_turned) ? turned_unit
                                                                  : 0.0,
            .proportion = exact,
        };
    };
    return preset_record(catalog, stage, preset).transform([&](const Record& look) {
        const auto bond = parts_in(look, "bond");
        return bond.empty() ? Search_index::Pattern{.edit = json_object(glz::obj{"stage", std::string_view{stage.name}, "base", preset}), .whole = true} : taken(look, bond.front());
    });
}

auto proportion_of(const Catalog& catalog, const glz::generic& step) -> std::optional<double> {
    Step own{};
    const auto read = Decoder{.catalog = catalog}.step(own, step, {});
    const auto measured = [&] {
        const auto bond = parts_in(own.record, "bond");
        const bool coursed = !bond.empty() && outlines_in(bond.front()).empty() && parts_in(bond.front(), "drawings").empty() && parts_in(bond.front(), "sizes").empty();
        return coursed ? proportion_in(own.record) : std::nullopt;
    };
    return read ? measured() : std::nullopt;
}

auto own_steps(const Catalog& catalog, const std::set<std::string_view>& leading, std::string_view name) -> std::vector<Search_index::Own_step> {
    const auto chain = catalog.chains.find(name);
    const auto steps = chain != catalog.chains.end() ? rows_in(chain->second, "stages") : std::span<const glz::generic>{};
    return std::views::indices(steps.size())
           | std::views::transform([&](std::size_t index) {
                 const auto stage = catalog.record(text_in(steps[index], "stage"));
                 const bool own = stage && leading.contains(stage->name);
                 return own ? std::vector{Search_index::Own_step{.stage = &*stage, .chain = chain, .index = index, .proportion = proportion_of(catalog, steps[index])}}
                            : own_steps(catalog, leading, text_in(steps[index], "chain"));
             })
           | std::views::join
           | std::ranges::to<std::vector>();
}

auto own_step(const Search_index::Look& body [[clang::lifetimebound]], const Search_index::Look& layer) -> std::optional<const Search_index::Own_step&> {
    return find(body.steps, layer.pattern ? layer.stage : nullptr, &Search_index::Own_step::stage);
}

auto takes_on(const Search_index::Look& body, const Search_index::Look& layer) -> bool {
    const auto own = own_step(body, layer);
    const auto fits = [&](const auto& pattern) {
        return pattern.whole || !own
               || (own->proportion && *own->proportion >= pattern.longest * (1.0 - close_proportion)
                   && std::abs(*own->proportion / pattern.proportion.value_or(*own->proportion) - 1.0) <= close_proportion);
    };
    return layer.pattern.transform(fits).value_or(true);
}

auto is_shown(material_role role) -> bool { return role == material_role_substance || role == material_role_finish || role == material_role_wear; }

auto general_families(std::span<const material_stage> stages) -> std::set<std::string> {
    const auto balance = std::ranges::fold_left(stages, std::map<std::string, std::int64_t>{}, [](std::map<std::string, std::int64_t> held, const material_stage& stage) static {
        held[stage.family] += (stage.role == material_role_substance ? 1 : 0) - (stage.role == material_role_finish ? 1 : 0);
        return held;
    });
    return balance | std::views::filter([](const auto& family) static { return family.second <= 0; }) | std::views::keys | std::ranges::to<std::set>();
}

auto index_of(std::shared_ptr<const Catalog> catalog, std::span<const material_search_entry> entries) -> std::shared_ptr<const Search_index> {
    const std::span<const material_stage> listed{catalog->stages};
    Lexicon lexicon{};
    auto members = catalog->records | std::views::transform([&](const Definition& record) { return std::pair{&record, members_of(lexicon, record)}; }) | std::ranges::to<std::map>();
    auto looks = std::views::enumerate(entries)
                 | std::views::transform([&](const auto& row) { return look_of(lexicon, std::get<1U>(row), static_cast<std::size_t>(std::get<0U>(row)) + 1U); })
                 | std::ranges::to<std::vector>();
    std::ranges::for_each(std::views::zip(catalog->records, listed) | std::views::filter([](const auto& pair) static { return is_shown(std::get<1U>(pair).role); }), [&](const auto& pair) -> void {
        const auto& [record, stage] = pair;
        looks.append_range(record.presets | std::views::transform([&](const material_preset& preset) { return look_of(lexicon, record, stage, preset); }));
    });
    looks.append_range(catalog->histories | std::views::transform([&](const material_chain& chain) { return look_of(lexicon, chain); }));
    auto bodies = listed
                  | std::views::filter([](const material_stage& stage) static { return stage.role == material_role_substance; })
                  | std::views::transform([&](const material_stage& stage) { return lexicon.numbers(stage.title); })
                  | std::views::filter([](const std::vector<std::uint32_t>& title) static { return title.size() == 1U; })
                  | std::views::join
                  | std::ranges::to<std::set>();
    const auto leading = leading_stages(*catalog);
    std::ranges::for_each(looks | std::views::filter([&](const Search_index::Look& look) { return look.role == material_role_finish && look.stage != nullptr && leading.contains(look.stage->name); }),
        [&](Search_index::Look& look) { look.pattern = pattern_of(*catalog, *look.stage, text_of(look.preset)); });
    std::ranges::for_each(looks | std::views::filter([](const Search_index::Look& look) static { return look.role == material_role_substance && look.stage == nullptr && look.record != nullptr; }),
        [&](Search_index::Look& look) { look.steps = own_steps(*catalog, leading, text_of(look.record)); });
    auto vocabulary = lexicon.words();
    std::ranges::for_each(looks | std::views::filter([](const Search_index::Look& look) static { return look.role == material_role_finish || look.role == material_role_wear; }),
        [&](Search_index::Look& look) { look.body = body_of(look, looks, vocabulary); });
    return std::make_shared<const Search_index>(Search_index{
        .catalog = std::move(catalog),
        .members = std::move(members),
        .looks = std::move(looks),
        .general = general_families(listed),
        .bodies = std::move(bodies),
        .vocabulary = std::move(vocabulary),
    });
}

// --- [QUERIES]

auto query_of(const Search_index& index, std::span<const std::u32string> typed) -> Query {
    const auto joins = [](const std::u32string& word) static { return std::ranges::contains(joining_words, word); };
    const bool only_joins = std::ranges::all_of(typed, joins);
    const auto over = [&](auto measure) { return index.vocabulary | std::views::transform(measure) | std::ranges::to<std::vector<float>>(); };
    auto words = std::views::indices(typed.size()) | std::views::transform([&](std::size_t at) {
        const auto& word = typed[at];
        const auto both = at + 1U < typed.size() ? word + typed[at + 1U] : std::u32string{};
        const bool counts = !word.empty() && (only_joins || !joins(word));
        auto near = over([&](const std::u32string& held) { return counts ? closeness(word, held, false) : 0.0F; });
        const bool known = std::ranges::any_of(near, [](float held) static { return held >= found_well; });
        return Word{
            .letters = word,
            .near = known || !counts ? std::move(near) : over([&](const std::u32string& held) { return closeness(word, held, true); }),
            .joined = over([&](const std::u32string& held) { return counts && held.starts_with(word) && shared_letters(both, held) > word.size() ? closeness(both, held, false) : 0.0F; }),
            .counts = counts,
        };
    }) | std::ranges::to<std::vector>();
    auto touched = std::views::indices(index.vocabulary.size()) | std::views::transform([&](std::size_t number) {
        const auto& held = index.vocabulary[number];
        return std::ranges::any_of(words, [&](const Word& word) { return word.near[number] > 0.0F || word.joined[number] > 0.0F || (word.counts && word.letters.starts_with(held)); });
    }) | std::ranges::to<std::vector<bool>>();
    return {.words = std::move(words), .touched = std::move(touched)};
}

auto read(const Search_index& index, const Query& query, const Search_index::Text& text) -> Reading {
    const auto letters = [&](std::size_t at) -> const std::u32string& { return index.vocabulary[text.words[at]]; };
    const auto step = [&](const Run& held) {
        const auto next = held.end < text.words.size() ? std::u32string_view{letters(held.end)} : std::u32string_view{};
        return !next.empty() && held.rest.starts_with(next) ? std::optional{Run{.rest = held.rest.substr(next.size()), .end = held.end + 1U}} : std::nullopt;
    };
    const auto runs = query.words | std::views::transform([&](const Word& word) {
        return std::views::indices(text.words.size()) | std::views::transform([&](std::size_t first) {
            const auto found = iterate(Run{.rest = word.letters, .end = first}, step);
            return found.rest.empty() ? found.end : first;
        }) | std::ranges::to<std::vector>();
    }) | std::ranges::to<std::vector>();
    const auto held = [&](std::size_t at, std::size_t place) {
        const auto& word = query.words[at];
        const auto number = text.words[place];
        const bool apart = std::ranges::any_of(runs[at] | std::views::take(place + 1U), [=](std::size_t end) { return end > place; });
        return std::max({apart ? 1.0F : word.near[number], word.joined[number], at > 0U ? query.words[at - 1U].joined[number] : 0.0F});
    };
    const auto most = [](auto values) static { return std::ranges::fold_left(std::move(values), 0.0F, [](float one, float other) static { return std::max(one, other); }); };
    const auto queried = std::views::indices(query.words.size());
    const auto placed = std::views::indices(text.words.size());
    const auto length = [&](std::size_t place) { return static_cast<float>(letters(place).size()); };
    const auto whole = std::ranges::fold_left(placed, 0.0F, [&](float sum, std::size_t place) { return sum + length(place); });
    const auto covered = std::ranges::fold_left(
        placed, 0.0F, [&](float sum, std::size_t place) { return sum + length(place) * most(queried | std::views::transform([&](std::size_t at) { return held(at, place); })); });
    return {
        .closeness =
            queried | std::views::transform([&](std::size_t at) { return most(placed | std::views::transform([&](std::size_t place) { return held(at, place); })); }) | std::ranges::to<std::vector>(),
        .covered = covered / std::max(whole, 1.0F),
    };
}

auto touches(const Query& query, const Search_index::Text& text) -> bool {
    return std::ranges::any_of(text.words, [&](std::uint32_t number) { return query.touched[number]; });
}

auto answers_of(const Reading& reading, const Search_index::Text& text) -> std::vector<Search_result::Answer> {
    return reading.closeness | std::views::transform([&](float close) {
        return close > 0.0F && (text.preset == nullptr || reading.covered >= names_it) ? Search_result::Answer{
                                  .worth = weight_of(text.kind) * close * std::lerp(whole_text, 1.0F, reading.covered),
                                  .closeness = close,
                                  .kind = text.kind,
                                  .text = text.shown,
                                  .place = text.place,
                                  .preset = text.preset,
                              }
                            : Search_result::Answer{};
    }) | std::ranges::to<std::vector>();
}

auto better(std::vector<Search_result::Answer> one, std::vector<Search_result::Answer> other) -> std::vector<Search_result::Answer> {
    return std::views::zip_transform([](Search_result::Answer& held, Search_result::Answer& next) static { return next.worth > held.worth ? std::move(next) : std::move(held); }, one, other)
           | std::ranges::to<std::vector>();
}

// --- [CONTROLS]

class Control_answers {
public:
    Control_answers(const Search_index& index [[clang::lifetimebound]], const Query& query [[clang::lifetimebound]])
        : index_{index}, query_{query} {}

    auto over(const Definition& stage) [[clang::lifetimebound]] -> const std::vector<Search_result::Answer>& {
        const auto known = known_.find(&stage);
        return known != known_.end() ? known->second : known_.emplace(&stage, gathered(stage)).first->second;
    }

private:
    auto gathered(const Definition& stage) -> std::vector<Search_result::Answer> {
        return std::ranges::fold_left(
            index_.get().members.find(&stage)->second, none(), [this](std::vector<Search_result::Answer> best, const Search_index::Member& member) { return better(std::move(best), within(member)); });
    }

    auto within(const Search_index::Member& member) -> std::vector<Search_result::Answer> {
        auto own = std::ranges::fold_left(member.texts | std::views::filter([this](const Search_index::Text& text) { return touches(query_, text); }),
            none(),
            [this](std::vector<Search_result::Answer> best, const Search_index::Text& text) { return better(std::move(best), answers_of(read(index_, query_, text), text)); });
        auto inner = member.part != nullptr ? raised(member, over(*member.part)) : none();
        const auto controls = [](const std::vector<Search_result::Answer>& held) static { return std::ranges::contains(held, material_answer_kind_control, &Search_result::Answer::kind); };
        const auto answered = std::ranges::count_if(own, [](const Search_result::Answer& answer) static { return answer.worth > 0.0F; });
        const bool together = member.part != nullptr ? controls(own) && controls(inner) : answered > 1;
        auto best = better(std::move(own), std::move(inner));
        std::ranges::for_each(best | std::views::filter([&](const Search_result::Answer& answer) { return together && (member.part == nullptr || answer.kind == material_answer_kind_control); }),
            [](Search_result::Answer& answer) static { answer.worth = std::min(1.0F, one_control * answer.worth); });
        return best;
    }

    static auto raised(const Search_index::Member& member, std::vector<Search_result::Answer> inner) -> std::vector<Search_result::Answer> {
        const auto& [title, meaning] = member.texts;
        std::ranges::for_each(inner | std::views::filter([](const Search_result::Answer& answer) static { return answer.worth > 0.0F; }), [&](Search_result::Answer& answer) {
            const bool direct = answer.kind == material_answer_kind_control && !answer.place.contains('.');
            answer.worth *= one_level;
            answer.text.insert(0UZ, direct ? title.shown + " " : std::string{});
            answer.place = std::format("{}.{}", meaning.place, answer.place);
        });
        return inner;
    }

    auto none() const -> std::vector<Search_result::Answer> { return std::vector<Search_result::Answer>(query_.get().words.size()); }

    std::reference_wrapper<const Search_index> index_;
    std::reference_wrapper<const Query> query_;
    std::map<const Definition*, std::vector<Search_result::Answer>> known_{};
};

// --- [MATCHES]

auto answered_by(const Search_index& index, const Query& query, Control_answers& controls, const Search_index::Look& look) -> Search_result {
    const auto placed = [](std::vector<Search_result::Answer> held) static {
        std::ranges::for_each(held | std::views::filter([](const Search_result::Answer& answer) static { return !answer.place.empty(); }),
            [](Search_result::Answer& answer) static { answer.place.insert(0U, "formed[0]."); });
        return held;
    };
    const auto count = query.words.size();
    Search_result start{.look = &look, .answers = look.stage != nullptr ? placed(controls.over(*look.stage)) : std::vector<Search_result::Answer>(count), .named = std::vector<float>(count)};
    return std::ranges::fold_left(
        look.texts | std::views::filter([&](const Search_index::Text& text) { return touches(query, text); }), std::move(start), [&](Search_result held, const Search_index::Text& text) {
            const auto reading = read(index, query, text);
            const bool names = text.kind == material_answer_kind_name && reading.covered >= names_it;
            held.answers = better(answers_of(reading, text), std::move(held.answers));
            held.named = std::views::zip_transform([=](float known, float close) { return names ? std::max(known, close) : known; }, held.named, reading.closeness) | std::ranges::to<std::vector>();
            return held;
        });
}

auto layers_for(const Search_index& index, const Query& query, std::span<const Search_result> found, std::size_t at) -> std::vector<std::reference_wrapper<const Search_result>> {
    const auto& word = query.words[at];
    const bool is_body = std::ranges::any_of(index.bodies, [&](std::uint32_t number) { return word.near[number] >= another_ending; });
    auto held =
        found
        | std::views::filter([&](const Search_result& result) { return !is_body && result.named[at] > 0.0F && (result.look->role == material_role_wear || result.look->role == material_role_finish); })
        | std::views::transform([](const Search_result& result) static { return std::cref(result); })
        | std::ranges::to<std::vector>();
    std::ranges::stable_sort(held, std::ranges::greater{}, [=](const Search_result& result) { return result.named[at]; });
    return held;
}

auto repatterned(Laid laid, const Search_index::Pattern& pattern, const Search_index::Own_step& own) -> std::optional<Laid> {
    const auto& [name, listed] = *own.chain;
    const auto edit = [&](glz::generic& step) {
        const auto kept = [&](std::string_view key) { return find(step.get_object(), key).transform([](glz::generic& value) static { return std::move(value); }); };
        step = pattern.whole ? json_object(glz::obj{"name", kept("name"), "on", kept("on")}, pattern.edit)
                             : json_object(glz::obj{"bond", pattern.edit["bond"], "angle", pattern.edit["angle"]}, std::move(step));
        laid.places.push_back(std::format("chains.{}.stages[{}]{}", name, own.index, pattern.whole ? "" : ".bond"));
        return std::move(laid);
    };
    auto& chains = laid.design.try_emplace("chains", glz::generic::object_t{}).first->second;
    return borrowed(chains.get_if<glz::generic::object_t>()).and_then([&](glz::generic::object_t& entries) {
        const auto present = find(entries, name);
        auto& chain = present ? *present : entries.emplace(name, laid_parts(listed)).first->second;
        auto* const stages = (chain.is_object() ? chain["stages"] : chain).get_if<glz::generic::array_t>();
        const auto step = stages != nullptr ? data::outcomes::at(std::span{*stages}, own.index) : std::nullopt;
        return step && text_in(*step, "stage") == own.stage->name ? step.transform(edit) : std::nullopt;
    });
}

auto composed(const Search_index::Look& body, std::span<const Search_index::Look* const> layers) -> std::optional<Laid> {
    const auto parsed = [](std::string_view text) static {
        glz::generic made{};
        return glz::read_json(made, text) ? std::optional<glz::generic>{} : std::optional{std::move(made)};
    };
    auto opened = parsed(body.design).and_then([](glz::generic document) static {
        return borrowed(document.get_if<glz::generic::object_t>()).transform([](glz::generic::object_t& design) static { return Laid{.design = std::move(design), .places = {}, .led = 0U}; });
    });
    const auto leaders = static_cast<std::size_t>(std::ranges::count_if(layers, [&](const Search_index::Look* layer) { return layer->pattern && !own_step(body, *layer); }));
    return std::ranges::fold_left(layers, std::move(opened), [&](std::optional<Laid> held, const Search_index::Look* layer) {
        const auto own = own_step(body, *layer);
        const auto added = [&](Laid laid) {
            const bool leads = layer->pattern.has_value();
            const std::string key = layer->role == material_role_wear ? "weathered" : "formed";
            auto& steps = laid.design[key];
            auto* const known = steps.get_if<glz::generic::array_t>();
            auto rows = known != nullptr ? std::move(*known) : glz::generic::array_t{};
            const auto place = leads ? laid.led : rows.size();
            const bool shifted = !leads && layer->role != material_role_wear;
            laid.places.push_back(std::format("{}[{}]", key, place + (shifted ? leaders - laid.led : 0UZ)));
            rows.insert(rows.begin() + static_cast<std::ptrdiff_t>(place), parsed(layer->laying).value_or(glz::generic{}));
            laid.led += leads ? 1U : 0U;
            steps = glz::generic(std::move(rows));
            return laid;
        };
        return std::move(held).and_then([&](Laid laid) { return own && layer->pattern ? repatterned(std::move(laid), *layer->pattern, *own) : std::optional{added(std::move(laid))}; });
    });
}

auto bodies_for(std::span<const Search_result> found, std::size_t at) -> std::vector<std::reference_wrapper<const Search_result>> {
    return found
           | std::views::filter([=](const Search_result& result) { return is_matter(*result.look) && result.named[at] >= another_ending; })
           | std::views::transform([](const Search_result& result) static { return std::cref(result); })
           | std::ranges::to<std::vector>();
}

auto with_layers(const Search_index& index, std::span<const Offered> offered, std::size_t thing, Search_result found) -> Search_result {
    constexpr std::string_view alone{"formed[0]"};
    const auto names = [](const Search_result::Answer& answer) static { return answer.kind == material_answer_kind_name || answer.kind == material_answer_kind_look; };
    const auto kin = [&](const Search_result& other) { return other.look->family == found.look->family; };
    const auto worth = [&](std::size_t at, const Search_result& other) { return weight_of(material_answer_kind_layer) * other.named[at] * (at == thing ? thing_as_layer : 1.0F); };
    const bool is_body = found.look->role == material_role_substance;
    const bool takes = (is_body || found.look->body) && !found.look->design.empty() && std::ranges::any_of(found.answers, names);
    const auto open = std::views::indices(takes ? found.answers.size() : 0U) | std::views::filter([&](std::size_t at) { return !names(found.answers[at]); }) | std::ranges::to<std::vector>();
    const auto asked = std::ranges::find_last_if(open, [&](std::size_t at) { return !is_body && std::ranges::any_of(offered[at].bodies, kin); });
    const auto under = asked.empty() ? std::nullopt : std::optional{Chosen_layer{.word = asked.front(), .layer = *std::ranges::find_if(offered[asked.front()].bodies, kin)}};
    const auto answer_at = [&](std::size_t at) -> const Search_result::Answer& {
        const auto& answer = found.answers[at];
        const auto& figure = under ? under->layer.get().answers[at] : answer;
        return figure.preset != nullptr && figure.worth > answer.worth ? figure : answer;
    };
    const auto chosen =
        open
        | std::views::transform([&](std::size_t at) -> std::optional<Chosen_layer> {
              const auto& layers = offered[at].layers;
              const auto other = [&](const Search_result& layer) { return layer.look != found.look && takes_on(*found.look, *layer.look); };
              const auto fits = [&](const Search_result& layer) { return other(layer) && (layer.look->role == material_role_wear || index.general.contains(layer.look->family) || kin(layer)); };
              const auto own = std::ranges::find_if(layers, [&](const Search_result& layer) { return other(layer) && kin(layer) && layer.named[at] >= another_ending; });
              const auto fitting = own != layers.end() ? own : std::ranges::find_if(layers, fits);
              const bool lays = fitting != layers.end() && !(under && under->word == at) && worth(at, *fitting) > answer_at(at).worth;
              return lays ? std::optional{Chosen_layer{.word = at, .layer = *fitting}} : std::nullopt;
          })
        | std::views::join
        | std::ranges::to<std::vector>();
    const auto layers = std::ranges::fold_left(chosen, std::vector(is_body ? 0UZ : 1UZ, found.look), [](std::vector<const Search_index::Look*> held, const Chosen_layer& row) static {
        const auto* const look = row.layer.get().look;
        held.insert(held.end(), std::ranges::contains(held, look) ? 0U : 1U, look);
        return held;
    });
    const auto answered = [&](const Chosen_layer& row, std::string place) {
        const Search_result& layer = row.layer;
        found.answers[row.word] = {
            .worth = worth(row.word, layer),
            .closeness = layer.named[row.word],
            .kind = material_answer_kind_layer,
            .text = layer.look->title,
            .place = std::move(place),
        };
    };
    const auto& base = is_body || !takes ? *found.look : under ? *under->layer.get().look : index.looks[*found.look->body];
    auto figures = open | std::views::filter([&](std::size_t at) { return answer_at(at).preset != nullptr && !std::ranges::contains(chosen, at, &Chosen_layer::word); });
    auto composition = takes && (!layers.empty() || !figures.empty()) ? composed(base, layers) : std::nullopt;
    std::ranges::for_each(composition, [&](Laid& made) {
        std::ranges::for_each(figures, [&](std::size_t at) {
            const auto& answer = answer_at(at);
            found.answers[at] = answer;
            auto& step = made.design["formed"].get_array()[made.led];
            const auto path = std::string_view{answer.place}.substr(alone.size() + 1U);
            const auto split = path.find('.');
            auto& field = step.get_object()[std::string{path.substr(0U, split)}];
            const auto preset = text_of(answer.preset);
            field = split == std::string_view::npos ? glz::generic(preset) : json_object(glz::obj{path.substr(split + 1U), preset});
        });
        const auto stood = std::format("formed[{}]", made.led);
        std::ranges::transform(found.answers | std::views::as_rvalue, found.answers.begin(), [&](Search_result::Answer answer) {
            const bool named = !is_body && names(answer);
            const auto& around = is_body || answer.preset != nullptr ? stood : made.places.front();
            return Search_result::Answer{
                .worth = answer.worth,
                .closeness = answer.closeness,
                .kind = named ? material_answer_kind_layer : answer.kind,
                .text = named ? std::string{found.look->title} : std::move(answer.text),
                .place = named                             ? std::string{around}
                         : answer.place.starts_with(alone) ? around + answer.place.substr(alone.size())
                                                           : std::move(answer.place),
                .preset = answer.preset
            };
        });
        std::ranges::for_each(chosen, [&](const Chosen_layer& row) { answered(row, made.places[static_cast<std::size_t>(std::ranges::find(layers, row.layer.get().look) - layers.begin())]); });
        std::ranges::for_each(under, [&](const Chosen_layer& row) { answered(row, stood); });
        found.design = glz::write_json(glz::generic(std::move(made.design))).value_or(std::string{});
        found.look = &base;
    });
    return found;
}

auto ordered(std::vector<Search_result> results, float least) -> std::vector<Search_result> {
    std::ranges::stable_sort(
        results, std::ranges::greater{}, [](const Search_result& result) static { return std::tuple{result.score, result.look->role == material_role_substance, result.look->stage == nullptr}; });
    const auto floor = results.empty() ? 0.0F : least * results.front().score;
    const auto last = std::ranges::find_if(results, [=](const Search_result& result) { return result.score <= 0.0F || result.score < floor; });
    results.erase(last, results.end());
    return results;
}

auto ranked(const Search_index& index, const Query& query, float least) -> Ranking {
    Control_answers controls{index, query};
    const auto found = index.looks | std::views::transform([&](const Search_index::Look& look) { return answered_by(index, query, controls, look); }) | std::ranges::to<std::vector>();
    const auto words = std::views::indices(query.words.size());
    const auto answered = words | std::views::transform([&](std::size_t at) {
        return std::ranges::fold_left(found, 0.0, [=](double sum, const Search_result& result) { return sum + double{result.answers[at].worth}; });
    }) | std::ranges::to<std::vector>();
    const auto weights = words
                         | std::views::transform([&](std::size_t at) { return query.words[at].counts ? std::log1p(static_cast<double>(found.size()) / (answered[at] + 0.5)) : 0.0; })
                         | std::ranges::to<std::vector>();
    const auto weighed = [&](auto measure) {
        return std::ranges::fold_left(words | std::views::filter([&](std::size_t at) { return answered[at] > 0.0; }), 0.0, [&](double sum, std::size_t at) { return sum + weights[at] * measure(at); });
    };
    const auto total = weighed([](std::size_t) static { return 1.0; });
    const auto offered =
        words | std::views::transform([&](std::size_t at) { return Offered{.layers = layers_for(index, query, found, at), .bodies = bodies_for(found, at)}; }) | std::ranges::to<std::vector>();
    const auto thing =
        std::ranges::fold_left(words | std::views::filter([&](std::size_t at) { return weights[at] > 0.0 && answered[at] > 0.0; }), 0UZ, [](std::size_t, std::size_t at) static { return at; });
    const auto scored = [&](Search_result held) {
        held.score = total > 0.0 ? static_cast<float>(weighed([&](std::size_t at) { return double{held.answers[at].worth}; }) / total) : 0.0F;
        return held;
    };
    const auto is_body = [](const Search_result& result) static { return result.look->role == material_role_substance; };
    auto results =
        found | std::views::transform([&](const Search_result& result) { return scored(is_body(result) ? with_layers(index, offered, thing, result) : result); }) | std::ranges::to<std::vector>();
    const auto worn = found | std::views::filter([](const Search_result& result) static { return result.look->body.has_value(); }) | std::views::transform([&](const Search_result& result) {
        return scored(with_layers(index, offered, thing, result));
    }) | std::ranges::to<std::vector>();
    const auto own = [&](const Search_result& held) -> Search_result& { return results[static_cast<std::size_t>(std::distance(index.looks.data(), held.look))]; };
    std::ranges::for_each(worn | std::views::filter([&](const Search_result& held) { return held.score > own(held).score; }), [&](const Search_result& held) { own(held) = held; });
    return {.results = ordered(std::move(results), least), .weights = weights};
}

auto matches_for(std::shared_ptr<const Search_index> index, std::span<const std::u32string> typed, float least) -> std::unique_ptr<material_matches> {
    const auto query = query_of(*index, typed);
    const auto every = [&] {
        auto results = index->looks | std::views::transform([](const Search_index::Look& look) static { return Search_result{.look = &look, .score = 1.0F}; }) | std::ranges::to<std::vector>();
        return Ranking{.results = std::move(results), .weights = {}};
    };
    auto [results, weights] = query.words.empty() ? every() : ranked(*index, query, least);
    auto terms = std::views::zip_transform([](const Word& word, double weight) static { return Search_term{.text = written(word.letters), .weight = weight}; }, query.words, weights)
                 | std::ranges::to<std::vector>();
    return std::make_unique<material_matches>(std::move(index), std::move(results), std::move(terms));
}

auto alike(const material_matches& matches, std::span<const imaging_appearance_measurement* _Nullable const> looks, const material_likeness& likeness, float least)
    -> std::unique_ptr<material_matches> {
    const auto answered = [&](std::size_t at) { return std::ranges::any_of(matches.results, [=](const Search_result& result) { return result.answers[at].worth > 0.0F; }); };
    const auto spoken =
        std::ranges::fold_left(std::views::indices(matches.terms.size()) | std::views::filter(answered), 0.0, [&](double sum, std::size_t at) { return sum + matches.terms[at].weight; });
    const auto whole = std::log1p(static_cast<double>(matches.index->looks.size()));
    const auto color = double{likeness.color};
    const auto texture = double{likeness.picture.octave_count > 0U ? likeness.texture : 0.0F};
    const auto apart = [&](const imaging_appearance_measurement& look) {
        const auto found = material_appearance_compare(&likeness.picture, &look, likeness.comparison);
        return (color * double{found.color.distance} + texture * double{found.texture.compared > 0U ? found.texture.distance : 1.0F}) / (color + texture);
    };
    auto results =
        std::views::zip_transform(
            [&](Search_result held, const imaging_appearance_measurement* _Nullable look) {
                held.distance = borrowed(look).transform(apart);
                held.score = static_cast<float>((double{held.score} * spoken + held.distance.transform([=](double distance) { return whole * std::exp(-distance); }).value_or(0.0)) / (spoken + whole));
                return held;
            },
            matches.results,
            looks)
        | std::ranges::to<std::vector>();
    return std::make_unique<material_matches>(matches.index, ordered(std::move(results), least), matches.terms);
}

}

// --- [INTERFACE]

extern "C" auto material_search_create(
    const material_library* library, const material_search_entry* _Nullable entries, size_t count, material_search* _Nullable* _Nonnull search, void* _Nullable* _Nullable error) noexcept
    -> scheduling_status {
    return answered(borrowed(error), contain([&] -> std::expected<void, scheduling::Failure> {
        *search = std::make_unique<material_search>(index_of(catalog_of(*library), borrowed(entries, count))).release();
        return {};
    }));
}

extern "C" auto material_search_find(
    const material_search* search, const char* text, size_t size, float least, material_matches* _Nullable* _Nonnull matches, void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return answered(borrowed(error), contain([&] -> std::expected<void, scheduling::Failure> {
        const auto held = borrowed(text, size);
        return letters_of({held.data(), held.size()}).transform([&](std::vector<utf8proc_int32_t> letters) {
            *matches = matches_for(search->index, runs_of(std::move(letters), [](utf8proc_int32_t point) static { return !is_space(point); }), std::clamp(least, 0.0F, 1.0F)).release();
        });
    }));
}

extern "C" auto material_matches_rank(const material_matches* matches,
    const imaging_appearance_measurement* _Nullable const* _Nonnull looks,
    const material_likeness* likeness,
    float least,
    material_matches* _Nullable* _Nonnull ranked,
    void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return answered(borrowed(error), contain([&] -> std::expected<void, scheduling::Failure> {
        const bool compares = likeness->picture.color_count > 0U && likeness->color + (likeness->picture.octave_count > 0U ? likeness->texture : 0.0F) > 0.0F;
        const auto rank = [&] { *ranked = alike(*matches, borrowed(looks, matches->results.size()), *likeness, std::clamp(least, 0.0F, 1.0F)).release(); };
        return compares ? std::expected<void, scheduling::Failure>{}.transform(rank) : failure(Cause::invalid, "a likeness needs a picture with colors, and a weight on its colors or its patterns");
    }));
}

extern "C" auto material_matches_read(const material_matches* matches) noexcept -> material_search_match_list {
    return {.matches = matches->matches.data(), .count = matches->matches.size(), .words = matches->words.data(), .word_count = matches->words.size()};
}

extern "C" auto material_matches_destroy(material_matches* _Nullable matches) noexcept -> void { const std::unique_ptr<material_matches> held{matches}; }

extern "C" auto material_search_destroy(material_search* _Nullable search) noexcept -> void { const std::unique_ptr<material_search> held{search}; }

extern "C" auto material_appearance_measure(
    const packed_float4* pixels, uint32_t columns, uint32_t rows, float width, imaging_appearance_measurement* measured, void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return answered(borrowed(error), contain([&] -> std::expected<void, scheduling::Failure> {
        const auto count = std::uint64_t{columns} * rows;
        const bool held = count > 0U && count <= std::numeric_limits<std::int32_t>::max() / 4U;
        std::vector<float> workspace(held ? imaging_appearance_workspace(columns, rows) : 0U);
        *measured = held ? imaging_appearance_measured(pixels, columns, rows, width, workspace.data()) : imaging_appearance_measurement{};
        return measured->color_count > 0U ? std::expected<void, scheduling::Failure>{} : failure(Cause::invalid, std::format("a picture of {} by {} pixels has none to measure", columns, rows));
    }));
}

extern "C" auto material_appearance_compare(const imaging_appearance_measurement* first, const imaging_appearance_measurement* second, imaging_appearance_comparison comparison) noexcept
    -> imaging_appearance_difference {
    std::array<float, imaging_appearance_comparison_workspace> workspace{};
    return imaging_appearance_difference_of(first, second, comparison, workspace.data());
}

}
