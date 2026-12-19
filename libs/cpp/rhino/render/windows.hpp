#pragma once

#include <RhRdkPlugIn.h>

#include <algorithm>
#include <bit>
#include <cstdint>
#include <expected>
#include <functional>
#include <utility>

#include "rhino/render/holds.hpp"
#include "rhino/render/windows.h"
#include "rhino/values/arguments.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/identities.h"
#include "rhino/values/pixels.h"

namespace rhino::render {

// --- [CONSTANTS] -----------------------------------------------------------------------

inline constexpr auto focal_blurs = values::Correspondence{
    values::Row{.encoded = rhino_focal_blur_none, .decoded = ON_FocalBlurModes::None},
    values::Row{.encoded = rhino_focal_blur_automatic, .decoded = ON_FocalBlurModes::Automatic},
    values::Row{.encoded = rhino_focal_blur_manual, .decoded = ON_FocalBlurModes::Manual}
};

inline constexpr auto mirrors = [](const auto& rows) static {
    return std::ranges::all_of(rows, [](const auto& row) static { return std::to_underlying(row.encoded) == std::to_underlying(row.decoded); });
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SESSIONS]

inline auto session_of(const rhino_uuid& id) -> std::expected<std::reference_wrapper<IRhRdkRenderSession>, values::Rhino_error> {
    return require_rdk(values::Rhino_error::missing).and_then([&id] { return values::present(RhRdkFindRenderSession(std::bit_cast<ON_UUID>(id)), values::Rhino_error::missing); });
}

// --- [VIEWS]

auto view_of(const rhino_render_view& given) -> std::expected<ON_3dmView, values::Rhino_error>;

auto read_focal_blur(const ON_3dmView& source, rhino_focal_blur mode, auto& read) -> void {
    read.blur = mode;
    read.blur_distance = source.FocalBlurDistance();
    read.blur_aperture = source.FocalBlurAperture();
    read.blur_jitter = source.FocalBlurJitter();
    read.blur_samples = source.FocalBlurSampleCount();
}

// --- [PIXELS]

inline auto fits(const rhino_region& region, ON_2iSize extent, int minimum = 1) -> bool {
    const auto [left, top, width, height] = region;
    return left >= 0 && top >= 0 && width >= minimum && height >= minimum && std::int64_t{left} + width <= extent.cx && std::int64_t{top} + height <= extent.cy;
}

}
