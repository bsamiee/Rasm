#pragma once

#include <RhRdkPlugIn.h>
#include <boost/scope/unique_resource.hpp>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <bit>
#include <cstdint>
#include <expected>
#include <functional>
#include <optional>
#include <type_traits>
#include <utility>

#include "holds.hpp"
#include "overlays.h"
#include "rhino/values/arguments.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/identities.h"
#include "rhino/values/pixels.h"
#include "windows.h"

namespace rhino::render {

// --- [VALUES] --------------------------------------------------------------------------

template <typename Flags>
inline constexpr auto flag_mask = std::ranges::fold_left(magic_enum::enum_values<Flags, magic_enum::as_flags<>>(),
    std::make_unsigned_t<std::underlying_type_t<Flags>>{},
    [](auto mask, Flags flag) static { return mask | std::bit_cast<std::make_unsigned_t<std::underlying_type_t<Flags>>>(flag); });

template <typename Encoded, typename Native>
inline constexpr bool matching_flags = std::cmp_equal(flag_mask<Encoded>, flag_mask<Native>);

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Code>
constexpr auto encoded(auto native) {
    return values::present(magic_enum::enum_cast<Code>(std::to_underlying(native)), values::Rhino_error::unsupported);
}

inline auto session_of(const rhino_uuid& id) -> std::expected<std::reference_wrapper<IRhRdkRenderSession>, values::Rhino_error> {
    return require_rdk(values::Rhino_error::missing).and_then([&id] { return values::present(RhRdkFindRenderSession(std::bit_cast<ON_UUID>(id)), values::Rhino_error::missing); });
}

struct Dispose_session {
    static auto operator()(const ON_UUID& session) noexcept -> void { rhino_render_window_destroy(std::bit_cast<rhino_uuid>(session)); }
};

auto open_session(const CRhinoDoc& document, const ON_UUID& engine, const ON_3dmView& camera, ON_2iSize size)
    -> std::expected<boost::scope::unique_resource<ON_UUID, Dispose_session>, values::Rhino_error>;

auto view_of(const rhino_render_view& given) -> std::expected<ON_3dmView, values::Rhino_error>;

auto read_camera(const ON_3dmView& source, std::optional<ON_Viewport&> destination, auto& read) -> std::expected<void, values::Rhino_error> {
    return values::build_from(
        [&](ON_Viewport& viewport, rhino_focal_blur mode) {
            viewport = source.m_vp;
            read.blur = mode;
            read.blur_distance = source.FocalBlurDistance();
            read.blur_aperture = source.FocalBlurAperture();
            read.blur_jitter = source.FocalBlurJitter();
            read.blur_samples = source.FocalBlurSampleCount();
        },
        values::present(destination, values::Rhino_error::invalid),
        encoded<rhino_focal_blur>(source.FocalBlurMode()));
}

auto read_channel(IRhRdkRenderWindow& window, const ON_UUID& channel, const rhino_pixels& block) -> std::expected<void, values::Rhino_error>;

auto draw_lines(const CRhinoDoc& document,
    const ON_3dmView& view,
    const CDisplayPipelineAttributes& attributes,
    rhino_overlay_features_flags features,
    const std::function<std::expected<void, values::Rhino_error>(const rhino_pixels&)>& receive) -> std::expected<void, values::Rhino_error>;

inline auto fits(const rhino_region& region, ON_2iSize extent) -> bool {
    const auto [left, top, width, height] = region;
    return left >= 0 && top >= 0 && width > 0 && height > 0 && std::int64_t{left} + width <= extent.cx && std::int64_t{top} + height <= extent.cy;
}

}
