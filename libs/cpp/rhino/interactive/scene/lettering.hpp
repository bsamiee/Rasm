#pragma once

#include <CoreText/CTLine.h>
#include <CoreText/CTRun.h>

#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <optional>
#include <span>
#include <tuple>
#include <vector>

#include "rhino/interactive/lists.h"
#include "rhino/values/identities.h"

namespace rhino::interactive::scene {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Claim : std::uint8_t { label, tick, readout, handle, inset };

enum class Verdict : std::uint8_t { pending, accepted, refused };

// --- [MODELS] --------------------------------------------------------------------------

struct Refusal;
struct Rows;
class Reader;

struct Font {
    std::reference_wrapper<const ON_Font> face;
};

struct Formatting {
    ON_UnitSystem units;
    ON::OBSOLETE_DistanceDisplayMode mode{};
    int precision{};
    ON_SHA1_Hash dimstyle;

    auto operator==(const Formatting&) const -> bool = default;
};

struct Word {
    ON_wString text;
    std::uint32_t font;
    rhino_range field{};
    std::uint32_t format{};
    std::uint16_t accelerator{};
    bool refused{};
    bool accent{};
    bool tabular{};
    double size{};
};

struct Glyph {
    CTRunRef run;
    CFRange range;
    ON_2dPoint position;
    ON_BoundingBox ink;
};

struct Line {
    std::shared_ptr<const __CTLine> shape;
    std::vector<Glyph> glyphs;
    ON_2dVector origin;
    ON_BoundingBox box;
    rhino_range field;
    std::uint32_t format;
    std::uint16_t accelerator;
    bool refused;
    bool accent;
};

struct Run {
    std::vector<Line> lines;
    ON_2dPoint min;
    ON_2dPoint max;
};

struct Candidate_key {
    Claim claim;
    std::uint32_t part;
    std::uint32_t primitive;
    std::uint32_t run;

    auto operator==(const Candidate_key&) const -> bool = default;
};

struct Field {
    std::uint32_t component;
    std::uint32_t format;
    ON_BoundingBox box;
    std::uint16_t accelerator{};
    Candidate_key candidate{};
    std::size_t occurrence{};
};

struct Placed_glyph {
    ON_2dPoint at;
    double angle;
};

struct Anchor {
    ON_2dPoint at{};
    double angle{};
    ON_BoundingBox box{};
    std::vector<Field> fields{};
    std::vector<Placed_glyph> glyphs{};
    std::vector<ON_Line> underlines{};
};

struct Lettering {
    std::uint64_t defined{};
    Formatting formatting;
    bool dark{};

    auto operator==(const Lettering&) const -> bool = default;
};

struct Text_key {
    Lettering lettering;
    std::uint64_t values;
    std::array<double, 2> sizes;
    std::uint32_t font;

    auto operator==(const Text_key&) const -> bool = default;
};

struct Text {
    Text_key key;
    std::optional<Run> run;
};

struct Option {
    Anchor anchor;
    double cost{};
};

struct Cover {
    ON_Line line;
    double weight;
};

struct Candidate {
    Anchor anchor{};
    std::vector<Option> options{};
    std::optional<ON_2dPoint> origin{};
    std::optional<std::uint32_t> chosen{};
    double most{std::numeric_limits<double>::infinity()};
    double depth{};
    double zoom{};
    std::uint32_t part{};
    std::uint32_t primitive{};
    std::uint32_t run{};
    std::int32_t priority{};
    Claim claim{};
    Verdict verdict{};
    bool stands{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline constexpr auto claim_of = [](const Candidate& held) static noexcept { return std::tuple{held.claim, held.part, held.primitive}; };

constexpr auto candidate_key_of(const Candidate& held) noexcept -> Candidate_key { return {.claim = held.claim, .part = held.part, .primitive = held.primitive, .run = held.run}; }

constexpr auto key_of(rhino_range range) noexcept -> std::uint64_t { return range.count == 0U ? std::uint64_t{0} : (std::uint64_t{range.first} << 32U) | range.count; }

constexpr auto font_of(const rhino_style& style, rhino_style_state state) noexcept -> std::uint32_t {
    const std::uint32_t font = std::span{style.states}[state].font;
    return font == 0U ? style.font : font - 1U;
}

auto text_of(const Rows& rows [[clang::lifetimebound]], rhino_range range) -> const ON_wString&;

auto readout_state_of(const Reader& reader) -> rhino_style_state;

auto decode_text(Rows rows, const rhino_display_list& list) -> std::expected<Rows, Refusal>;

}
