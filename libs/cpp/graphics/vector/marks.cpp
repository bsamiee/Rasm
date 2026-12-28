#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <ranges>

#include "data/outcomes/borrowed.hxx"
#include "paths.h"
#include "paths.hxx"

// --- [INTERFACE]

auto vector_marks(vector_paths paths, vector_pattern pattern, vector_mark* _Nullable marks) noexcept -> std::size_t try {
    const auto outlines = graphics::vector::outlined(paths);
    const auto draw = [&](std::size_t first, std::size_t index) {
        const graphics::vector::Measured_contour line{outlines, outlines.contours[index]};
        const double intervals = pattern.spacing > 0 && line.whole() > 0 ? line.whole() / double{pattern.spacing} : 0;
        const auto count = intervals > 0 ? static_cast<std::size_t>(std::min(line.closed ? std::ceil(intervals) : std::floor(intervals) + 1, double{vector_curve_limit})) : 0UZ;
        const auto output = data::outcomes::borrowed(marks, first + count);
        const auto rows = output.last(std::min(count, output.size()));
        std::ranges::transform(
            std::views::indices(rows.size()), rows.begin(), [&](std::size_t at) { return line.at(static_cast<double>(at) * double{pattern.spacing}, static_cast<std::uint32_t>(index)); });
        return first + count;
    };
    return std::ranges::fold_left(std::views::indices(outlines.contours.size()), 0UZ, draw);
} catch (...) {
    return 0UZ;
}
