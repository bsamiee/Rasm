#pragma once

#include <algorithm>
#include <bit>
#include <cstdint>
#include <expected>
#include <memory>
#include <stop_token>
#include <type_traits>
#include <utility>

#include <IRhRdkRenderWindow.h>
#include <RhRdkContent.h>
#include <RhRdkPlugIn.h>
#include <boost/scope/unique_resource.hpp>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include "data/outcomes/requirements.hxx"
#include "rhino/enumerations.hxx"
#include "rhino/errors.hxx"
#include "rhino/identities.h"
#include "rhino/pixels.h"
#include "rhino/registrations.hxx"
#include "rhino/slot_map.hxx"
#include "rhino/views.h"

#include "realtime.h"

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

struct Dispose_session {
    static auto operator()(const ON_UUID& session) noexcept -> void;
};

// --- [REALTIME_MODES]

struct Realtime_mode;

class Realtime_modes {
public:
    static constexpr std::uint32_t pool_count{1U};

    explicit Realtime_modes(std::uint32_t first_pool, std::stop_token session = {})
        : closing_{std::move(session)}, modes_{first_pool} {}

    auto add(const rhino_realtime_mode& mode, rhino_realtime_callbacks callbacks) -> std::expected<rhino_handle, values::Rhino_error>;

    auto show(const rhino_realtime_state& stated, rhino_handle mode, std::uint32_t instance) const -> std::expected<void, values::Rhino_error>;

    auto release(rhino_handle handle) noexcept -> std::expected<void, values::Rhino_error>;

private:
    const std::stop_token closing_;
    values::Slot_map<std::shared_ptr<Realtime_mode>> modes_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [UPDATES]

inline auto require_rdk(values::Rhino_error unavailable) noexcept -> std::expected<void, values::Rhino_error> { return data::outcomes::require(RhRdkIsAvailable(), unavailable); }

auto hold_content_changes(std::int32_t expected_changes, bool wait_cursor) -> std::expected<values::Lease, values::Rhino_error>;

// --- [SESSIONS]

auto open_session(const CRhinoDoc& document, const ON_UUID& engine, const ON_3dmView& camera, ON_2iSize size)
    -> std::expected<boost::scope::unique_resource<ON_UUID, Dispose_session>, values::Rhino_error>;

auto view_of(const rhino_render_view& given) -> std::expected<ON_3dmView, values::Rhino_error>;

auto read_camera(const ON_3dmView& source, ON_Viewport& destination [[clang::lifetimebound]]) -> std::expected<rhino_render_view, values::Rhino_error>;

auto read_channel(IRhRdkRenderWindow& window, const ON_UUID& channel, const rhino_pixels& block) -> std::expected<void, values::Rhino_error>;

}
