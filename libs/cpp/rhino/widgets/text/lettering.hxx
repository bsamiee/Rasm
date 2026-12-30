#pragma once

#include <CoreText/CoreText.h>

#include <array>
#include <compare>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <optional>
#include <span>
#include <vector>

#include "formats.hxx"
#include "rhino/identities.h"
#include "rhino/widgets/lists/display_lists.h"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct Draw_pass;
struct Glyph_atlas;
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

struct Placed_glyph {
    ON_2dPoint at;
    double angle;

    auto operator==(const Placed_glyph& other) const -> bool { return at == other.at && std::is_eq(angle <=> other.angle); }
};

struct Raster_key {
    ON_Color ink;
    ON_Color accent;
    double angle;
    ON_4iRect region;
    std::vector<Placed_glyph> glyphs;

    auto operator==(const Raster_key& other) const -> bool {
        return ink == other.ink && accent == other.accent && std::is_eq(angle <=> other.angle) && region == other.region && glyphs == other.glyphs;
    }
};

struct Raster {
    Raster_key key;
    std::shared_ptr<const std::vector<std::uint8_t>> pixels;
    CRhinoCacheHandle cache{};
};

struct Run {
    std::vector<Line> lines;
    ON_2dPoint min;
    ON_2dPoint max;
    std::optional<Raster> raster{};
    std::shared_ptr<const Glyph_atlas> atlas{};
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

    auto operator<=>(const Candidate_key&) const -> std::strong_ordering = default;
};

struct Field {
    std::uint32_t component;
    std::uint32_t format;
    ON_BoundingBox box;
    std::uint16_t accelerator{};
    Candidate_key candidate{};
    std::size_t occurrence{};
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

// --- [DRAWING]

auto measure(std::span<const Word> words, const Rows& rows, const rhino_style& row, double size, double dpi, bool on_track = false) -> Run;

auto write(const Draw_pass& target, Run& run, const Anchor& anchor, const Resolved_style& style) -> void;

auto plate_of(const Run& run, const rhino_style& row, double dpi) -> ON_BoundingBox;

auto anchor_of(const Run& run, ON_2dPoint at, double angle, const rhino_style& row, double dpi) -> Anchor;

// --- [COORDINATES]

auto text_xform_of(ON_2dPoint at, double angle) -> ON_Xform;

}
