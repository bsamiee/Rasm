#pragma once

#include <dispatch/dispatch.h>
#include <pthread.h>

#include <expected>
#include <memory>

#include "boundary.hpp"
#include "data/outcomes/requirements.hpp"
#include "errors.hpp"

namespace rhino::values {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto on_main_thread() noexcept -> bool { return pthread_main_np() != 0 && ::RhinoIsMainThread(); }

inline auto require_main_thread() noexcept -> std::expected<void, Rhino_error> { return data::outcomes::require(on_main_thread(), Rhino_error::declined); }

template <typename Owned>
struct Release_on_main_thread {
    static auto operator()(Owned* _Nullable owned) noexcept -> void {
        constexpr auto destroy = [](void* _Nullable address) static noexcept { contain([address] { const std::unique_ptr<Owned> adopted{static_cast<Owned*>(address)}; }); };
        owned == nullptr || on_main_thread() ? destroy(owned) : dispatch_async_f(dispatch_get_main_queue(), owned, destroy);
    }
};

}
