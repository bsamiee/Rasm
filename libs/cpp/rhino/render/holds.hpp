#pragma once

#include <RhRdkPlugIn.h>

#include <cstdint>
#include <expected>
#include <memory>

#include "data/handles/slot_map.hpp"
#include "rhino/events/events.h"
#include "rhino/render/windows.h"
#include "rhino/values/arguments.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/identities.h"

namespace rhino::render {

// --- [CONSTANTS] -----------------------------------------------------------------------

inline constexpr auto content_kinds = values::Correspondence{
    values::Row{.encoded = rhino_content_kind_unset, .decoded = CRhRdkContent::Kinds::Unset},
    values::Row{.encoded = rhino_content_kind_material, .decoded = CRhRdkContent::Kinds::Material},
    values::Row{.encoded = rhino_content_kind_environment, .decoded = CRhRdkContent::Kinds::Environment},
    values::Row{.encoded = rhino_content_kind_texture, .decoded = CRhRdkContent::Kinds::Texture}
};

inline constexpr auto focal_blurs = values::Correspondence{
    values::Row{.encoded = rhino_focal_blur_none, .decoded = ON_FocalBlurModes::None},
    values::Row{.encoded = rhino_focal_blur_automatic, .decoded = ON_FocalBlurModes::Automatic},
    values::Row{.encoded = rhino_focal_blur_manual, .decoded = ON_FocalBlurModes::Manual}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto require_rdk(values::Rhino_error refusal) noexcept -> std::expected<void, values::Rhino_error> { return values::require(RhRdkIsAvailable(), refusal); }

// --- [SERVICES] ------------------------------------------------------------------------

class Holds {
public:
    static constexpr std::uint32_t pool_count{1U};

    explicit Holds(std::uint32_t first_pool) noexcept
        : pauses_{first_pool} {}

    auto pause(std::int32_t expected_changes, bool wait_cursor) -> std::expected<rhino_handle, values::Rhino_error> {
        return values::require(expected_changes >= -1, values::Rhino_error::out_of_range).and_then([] { return require_rdk(values::Rhino_error::declined); }).and_then([&] {
            return pauses_.add([&] { return std::make_unique<CRhRdkDisplayUpdate>(expected_changes, wait_cursor); });
        });
    }

    auto release(rhino_handle handle) noexcept -> std::expected<void, values::Rhino_error> { return pauses_.remove(handle); }

private:
    data::handles::Slot_map<std::unique_ptr<CRhRdkDisplayUpdate>, rhino_handle, values::Rhino_error> pauses_;
};

}
