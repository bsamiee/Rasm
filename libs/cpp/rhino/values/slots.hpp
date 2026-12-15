#pragma once

#include <ankerl/unordered_dense.h>

#include <memory>
#include <mutex>

namespace rhino::values {

// --- [SERVICES] ------------------------------------------------------------------------

template <typename Value>
class Process_slots {
public:
    static auto slot_for(const ON_UUID& id) -> std::shared_ptr<Value> {
        [[clang::no_destroy]] static Registry registry;
        const std::scoped_lock lock{registry.guard};
        const auto found = registry.entries.find(id);
        return found == registry.entries.end() ? registry.entries.emplace(id, std::make_shared<Value>()).first->second : found->second;
    }

private:
    struct Registry {
        std::mutex guard{};
        ankerl::unordered_dense::map<ON_UUID, std::shared_ptr<Value>, ON_UuidHasher> entries{};
    };
};

}
