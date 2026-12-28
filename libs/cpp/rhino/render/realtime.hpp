#pragma once

#include <cstdint>
#include <expected>
#include <flat_map>
#include <memory>
#include <stop_token>
#include <utility>

#include "data/handles/slot_map.hpp"
#include "realtime.h"
#include "rhino/values/callbacks.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/identities.h"
#include "rhino/values/registrations.hpp"

namespace rhino::render {

// --- [TYPES] ---------------------------------------------------------------------------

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
    data::handles::Slot_map<std::shared_ptr<Realtime_mode>, rhino_handle, values::Rhino_error> modes_;
};

}
