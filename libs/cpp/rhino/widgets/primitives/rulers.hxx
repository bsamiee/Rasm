#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <optional>
#include <vector>

#include "rhino/widgets/lists/display_lists.h"
#include "rhino/widgets/lists/rows.hxx"
#include "rhino/widgets/text/lettering.hxx"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

class Reader;
struct Track;
struct View;

struct Major {
    double value;
    double index;
    std::optional<Run> run{};
};

struct Majors_key {
    Lettering lettering;
    std::array<double, 2> sizes{};
    std::uint32_t primitive{};
    std::uint32_t font{};

    auto operator==(const Majors_key&) const -> bool = default;
};

struct Lettered_majors {
    Majors_key key;
    std::vector<std::vector<Major>> graduations;
};

struct Mark {
    Anchor anchor{};
    ON_3dPoint root{};
    double reach{};
    double fade{};
    std::size_t graduation{};
    std::size_t major{};
};

struct Marks_key {
    std::optional<Primitive_key> ruler;
    Majors_key majors;
    std::optional<ON_2dPoint> pointer;
    ON_Xform device;
    ON_4iRect port{};
    std::vector<ON_PlaneEquation> sections{};

    auto operator==(const Marks_key&) const -> bool = default;
};

struct Ruler_cell {
    std::array<ON_3dPoint, 4> corners;
    double along;
};

struct Ruler_station {
    double value;
    bool major;
};

struct Marks {
    std::optional<Marks_key> key{};
    std::optional<Lettered_majors> majors{};
    std::vector<ON_Line> lines{};
    std::vector<double> line_positions{};
    std::vector<bool> major{};
    std::vector<Ruler_cell> cells{};
    std::vector<Mark> labels{};
    std::optional<std::size_t> tick_graduation{};
    std::vector<Ruler_station> stations{};
};

struct Margin {
    ON_2dPoint at;
    ON_2dVector outward;
    ON_Interval extent;
    double reach;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto ruler_curve_of(const Reader& reader, const rhino_ruler& ruler, const Track& track) -> std::unique_ptr<ON_Curve>;

auto rung_of(const Reader& reader, const rhino_ruler& ruler, const rhino_graduation& graduation) -> std::function<std::optional<double>(double)>;

auto marks_of(const Reader& reader [[clang::lifetimebound]], std::uint32_t primitive, const View& view, const CRhinoDisplayPipeline& pipeline) -> const Marks&;

auto margin_of(const Reader& reader, std::uint32_t primitive, const View& view) -> std::optional<Margin>;

}
