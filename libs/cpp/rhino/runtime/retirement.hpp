#pragma once

#include <dispatch/dispatch.h>

#include <memory>
#include <utility>
#include <vector>

namespace rasm::rhino {

// --- [SERVICES] ------------------------------------------------------------------------

class ProtectedRegion {
public:
    // --- [LIFETIME]

    ProtectedRegion() noexcept {
        if (outermost == nullptr) {
            outermost = this;
        }
    }

    ProtectedRegion(const ProtectedRegion&) = delete("a region protects the frame that declares it");
    ProtectedRegion(ProtectedRegion&&) = delete("a region protects the frame that declares it");
    auto operator=(const ProtectedRegion&) -> ProtectedRegion& = delete("a region protects the frame that declares it");
    auto operator=(ProtectedRegion&&) -> ProtectedRegion& = delete("a region protects the frame that declares it");

    ~ProtectedRegion() {
        if (outermost == this) {
            outermost = nullptr;
            for (std::shared_ptr<void>& object : retired_) {
                retire(std::move(object));
            }
        }
    }

    // --- [RETIREMENT]

    static auto end(std::shared_ptr<void> object) -> void {
        if (::RhinoIsMainThread() && outermost == nullptr) {
            object.reset();
        } else {
            retire(std::move(object));
        }
    }

    static auto retire(std::shared_ptr<void> object) -> void {
        dispatch_async_f(dispatch_get_main_queue(), std::make_unique<std::shared_ptr<void>>(std::move(object)).release(), [](void* context) {
            const std::unique_ptr<std::shared_ptr<void>> retired{static_cast<std::shared_ptr<void>*>(context)};
            if (outermost != nullptr) {
                outermost->retired_.push_back(std::move(*retired));
            }
        });
    }

private:
    static inline constinit thread_local ProtectedRegion* outermost = nullptr;

    std::vector<std::shared_ptr<void>> retired_;
};

}
