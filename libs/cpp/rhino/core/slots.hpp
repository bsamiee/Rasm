#pragma once

#include <ankerl/unordered_dense.h>

#include <memory>
#include <mutex>

namespace rasm::rhino {

// --- [SERVICES] ------------------------------------------------------------------------

template <typename Value>
class Process_slots {
public:
    static auto slot_for(const ON_UUID& id) -> std::shared_ptr<Value> {
        std::call_once(ready, [] static { registry = std::make_unique<Registry>().release(); });
        const std::scoped_lock lock{registry->guard};
        std::shared_ptr<Value>& slot = registry->entries[id];
        slot = slot == nullptr ? std::make_shared<Value>() : slot;
        return slot;
    }

private:
    struct Registry {
        std::mutex guard{};
        ankerl::unordered_dense::map<ON_UUID, std::shared_ptr<Value>, ON_UuidHasher> entries{};
    };

    static inline constinit std::once_flag ready{};
    static inline constinit Registry* _Nullable registry{nullptr};
};

}
