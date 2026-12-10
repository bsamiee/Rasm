#pragma once

#include <ankerl/unordered_dense.h>

#include <array>
#include <atomic>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <mutex>
#include <utility>

namespace rasm::rhino {

// --- [MODELS] --------------------------------------------------------------------------

struct Uuid_hash : ankerl::unordered_dense::hash<std::pair<std::uint64_t, std::uint64_t>> {
    auto operator()(const ON_UUID& id) const noexcept -> std::size_t {
        const auto [lo, hi] = std::bit_cast<std::array<std::uint64_t, 2>>(id);
        return ankerl::unordered_dense::hash<std::pair<std::uint64_t, std::uint64_t>>::operator()({lo, hi});
    }
};

// --- [SERVICES] ------------------------------------------------------------------------

template <typename Value>
class Process_slots {
public:
    static auto slot_for(const ON_UUID& id) -> std::shared_ptr<Value> {
        Registry& held = ensure_registry();
        const std::scoped_lock lock{held.guard};
        auto& slot = held.entries[id];
        if (slot == nullptr) {
            slot = std::make_shared<Value>();
        }
        return slot;
    }

private:
    struct Registry {
        std::mutex guard{};
        ankerl::unordered_dense::map<ON_UUID, std::shared_ptr<Value>, Uuid_hash> entries{};
    };

    static auto ensure_registry() -> Registry& {
        if (Registry* const existing = registry.load(std::memory_order_acquire); existing != nullptr) {
            return *existing;
        }
        auto created = std::make_unique<Registry>();
        Registry* expected = nullptr;
        if (registry.compare_exchange_strong(expected, created.get(), std::memory_order_acq_rel, std::memory_order_acquire)) {
            return *created.release();
        }
        return *expected;
    }

    static inline constinit std::atomic<Registry* _Nullable> registry{nullptr};
};

}
