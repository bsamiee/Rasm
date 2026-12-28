#pragma once

#include <RhRdkPlugIn.h>
#include <boost/scope/unique_resource.hpp>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <bit>
#include <cstdint>
#include <expected>
#include <flat_map>
#include <functional>
#include <memory>
#include <optional>
#include <stop_token>
#include <type_traits>
#include <utility>

#include "data/outcomes/requirements.hpp"
#include "realtime.h"
#include "rhino/boundary.hpp"
#include "rhino/enumerations.hpp"
#include "rhino/errors.hpp"
#include "rhino/identities.h"
#include "rhino/pixels.h"
#include "rhino/registrations.hpp"
#include "rhino/slot_map.hpp"
#include "rhino/threads.hpp"
#include "rhino/views.h"
#include "sessions.h"

namespace rhino::render {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr auto content_kinds = values::Correspondence{
    values::Row{.encoded = rhino_content_kind_unset, .decoded = CRhRdkContent::Kinds::Unset},
    values::Row{.encoded = rhino_content_kind_material, .decoded = CRhRdkContent::Kinds::Material},
    values::Row{.encoded = rhino_content_kind_environment, .decoded = CRhRdkContent::Kinds::Environment},
    values::Row{.encoded = rhino_content_kind_texture, .decoded = CRhRdkContent::Kinds::Texture}
};

template <typename Flags>
inline constexpr auto flag_mask = std::ranges::fold_left(magic_enum::enum_values<Flags, magic_enum::as_flags<>>(),
    std::make_unsigned_t<std::underlying_type_t<Flags>>{},
    [](auto mask, Flags flag) static { return mask | std::bit_cast<std::make_unsigned_t<std::underlying_type_t<Flags>>>(flag); });

template <typename Encoded, typename Native>
inline constexpr bool matching_flags = std::cmp_equal(flag_mask<Encoded>, flag_mask<Native>);

// --- [TYPES] ---------------------------------------------------------------------------

// --- [SESSIONS]

auto control_session(const rhino_uuid& id, rhino_render_session_command command) -> std::expected<void, values::Rhino_error>;

struct Dispose_session {
    static auto operator()(const ON_UUID& session) noexcept -> void {
        values::contain([&session] { return control_session(std::bit_cast<rhino_uuid>(session), rhino_render_session_command_dispose); });
    }
};

class Display_updates {
public:
    static constexpr std::uint32_t pool_count{1U};

    explicit Display_updates(std::uint32_t first_pool)
        : updates_{first_pool} {}

    auto begin(std::int32_t expected_changes, bool wait_cursor) -> std::expected<rhino_handle, values::Rhino_error>;

    auto release(rhino_handle handle) noexcept -> std::expected<void, values::Rhino_error> { return data::outcomes::all(updates_.take(handle)); }

private:
    values::Slot_map<std::unique_ptr<CRhRdkDisplayUpdate>> updates_;
};

// --- [REALTIME_MODES]

class Realtime_engine;

struct Realtime_mode final : values::Live_registration {
    values::Registration<rhino_realtime_callbacks> callbacks;
    rhino_realtime_hud_flags hud;
    bool fast_draw;
    bool capture_progress;
    values::Unfair_lock gate{};
    std::flat_map<std::uint32_t, std::weak_ptr<Realtime_engine>> engines{};
    std::uint64_t next{};

    Realtime_mode(values::Registration<rhino_realtime_callbacks> held, rhino_realtime_hud_flags shown, bool fast, bool captured) noexcept
        : callbacks{std::move(held)}, hud{shown}, fast_draw{fast}, capture_progress{captured} {}
};

class Realtime_modes {
public:
    static constexpr std::uint32_t pool_count{1U};

    explicit Realtime_modes(std::uint32_t first_pool, std::stop_token session = {})
        : closing_{std::move(session)}, modes_{first_pool} {}

    auto add(const rhino_realtime_mode& mode, rhino_realtime_callbacks callbacks) -> std::expected<rhino_handle, values::Rhino_error>;

    auto show(const rhino_realtime_state& stated, rhino_handle mode, std::uint32_t instance) const -> std::expected<void, values::Rhino_error>;

    auto release(rhino_handle handle) noexcept -> std::expected<void, values::Rhino_error> { return modes_.take(handle).transform(values::Live_registration::retire); }

private:
    std::stop_token closing_;
    values::Slot_map<std::shared_ptr<Realtime_mode>> modes_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [UPDATES]

inline auto require_rdk(values::Rhino_error unavailable) noexcept -> std::expected<void, values::Rhino_error> { return data::outcomes::require(RhRdkIsAvailable(), unavailable); }

inline auto Display_updates::begin(std::int32_t expected_changes, bool wait_cursor) -> std::expected<rhino_handle, values::Rhino_error> {
    return data::outcomes::require(expected_changes >= -1, values::Rhino_error::out_of_range).and_then([] { return require_rdk(values::Rhino_error::declined); }).and_then([&] {
        return updates_.add([&] { return std::make_unique<CRhRdkDisplayUpdate>(expected_changes, wait_cursor); });
    });
}

// --- [SESSIONS]

template <typename Code>
constexpr auto encoded(auto native) {
    return data::outcomes::present(magic_enum::enum_cast<Code>(std::to_underlying(native)), values::Rhino_error::unsupported);
}

inline auto session_of(const rhino_uuid& id) -> std::expected<std::reference_wrapper<IRhRdkRenderSession>, values::Rhino_error> {
    return require_rdk(values::Rhino_error::missing).and_then([&id] { return data::outcomes::present(RhRdkFindRenderSession(std::bit_cast<ON_UUID>(id)), values::Rhino_error::missing); });
}

auto open_session(const CRhinoDoc& document, const ON_UUID& engine, const ON_3dmView& camera, ON_2iSize size)
    -> std::expected<boost::scope::unique_resource<ON_UUID, Dispose_session>, values::Rhino_error>;

auto view_of(const rhino_render_view& given) -> std::expected<ON_3dmView, values::Rhino_error>;

auto read_camera(const ON_3dmView& source, std::optional<ON_Viewport&> destination, auto& read) -> std::expected<void, values::Rhino_error> {
    return data::outcomes::build_from(
        [&](ON_Viewport& viewport, rhino_focal_blur mode) {
            viewport = source.m_vp;
            read.blur = mode;
            read.blur_distance = source.FocalBlurDistance();
            read.blur_aperture = source.FocalBlurAperture();
            read.blur_jitter = source.FocalBlurJitter();
            read.blur_samples = source.FocalBlurSampleCount();
        },
        data::outcomes::present(destination, values::Rhino_error::invalid),
        encoded<rhino_focal_blur>(source.FocalBlurMode()));
}

auto read_channel(IRhRdkRenderWindow& window, const ON_UUID& channel, const rhino_pixels& block) -> std::expected<void, values::Rhino_error>;

inline auto fits(const rhino_region& region, ON_2iSize extent) -> bool {
    const auto [left, top, width, height] = region;
    return left >= 0 && top >= 0 && width > 0 && height > 0 && std::int64_t{left} + width <= extent.cx && std::int64_t{top} + height <= extent.cy;
}

}
