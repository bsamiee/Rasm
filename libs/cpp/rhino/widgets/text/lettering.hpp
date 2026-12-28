#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <span>
#include <vector>

#include "formats.hpp"
#include "rhino/identities.h"
#include "rhino/widgets/lists.h"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct Refusal;
struct Resolved_style;
struct Rows;

// --- [TEXT]

struct Font {
    std::reference_wrapper<const ON_Font> face;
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

// --- [PLACEMENT]

enum class Claim : std::uint8_t { label, tick, readout, handle, inset };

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

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TEXT]

constexpr auto range_key(rhino_range range) noexcept -> std::uint64_t { return range.count == 0U ? std::uint64_t{0} : (std::uint64_t{range.first} << 32U) | range.count; }

constexpr auto font_of(const rhino_style& style, rhino_style_state state) noexcept -> std::uint32_t {
    const std::uint32_t font = std::span{style.states}[state].font;
    return font == 0U ? style.font : font - 1U;
}

auto text_of(const Rows& rows [[clang::lifetimebound]], rhino_range range) -> const ON_wString&;

auto decode_text(Rows rows, const rhino_display_list& list) -> std::expected<Rows, Refusal>;

// --- [DRAWING]

auto measure(std::span<const Word> words, const Rows& rows, const rhino_style& row, double size, double dpi, bool railed = false) -> Run;

auto write(CRhinoDisplayPipeline& pipeline, const Run& run, const Anchor& anchor, const Resolved_style& style) -> void;

auto plate_of(const Run& run, const rhino_style& row, double dpi) -> ON_BoundingBox;

auto anchor_of(const Run& run, ON_2dPoint at, double angle, const rhino_style& row, double dpi) -> Anchor;

// --- [COORDINATES]

auto shifted(ON_2dPoint at, double angle, ON_2dVector shift) -> ON_2dPoint;

}
