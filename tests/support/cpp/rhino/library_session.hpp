#pragma once

#include <CoreFoundation/CFRunLoop.h>
#include <opennurbs.h>

#include <atomic>
#include <bit>
#include <chrono>
#include <concepts>
#include <expected>
#include <functional>
#include <future>
#include <memory>
#include <type_traits>
#include <utility>

#include "rhino/session/display.h"
#include "rhino/session/library.h"
#include "rhino/values/errors.h"
#include "rhino/values/identities.h"

namespace test {

// --- [SERVICES] ------------------------------------------------------------------------

struct Library_session {
    rhino_uuid product = std::bit_cast<rhino_uuid>(ON_CreateId());
    std::unique_ptr<rhino_session, std::constant_wrapper<rhino_close>> ownership{};
    rhino_status opened = rhino_open(product, std::out_ptr(ownership));
};

class Display_list_registration {
    struct Receipt {
        std::atomic<unsigned> releases{};
        std::shared_ptr<Receipt> native_owner;
    };

public:
    [[nodiscard]] static auto add(rhino_session* session, const rhino_display_list& list) -> std::expected<Display_list_registration, rhino_status> {
        auto receipt = std::make_shared<Receipt>();
        receipt->native_owner = receipt;
        const rhino_display_callbacks callbacks{
            .on = [](void*, const rhino_display_event*) static noexcept { return rhino_status_done; },
            .released = [](void* context) static noexcept {
                auto& completed = *static_cast<Receipt*>(context);
                const auto previous = completed.releases.fetch_add(1U, std::memory_order_relaxed);
                const auto released = previous == 0U ? std::move(completed.native_owner) : std::shared_ptr<Receipt>{};
            },
            .context = receipt.get()
        };
        rhino_handle handle{};
        const auto status = rhino_display_list_add(session, &list, callbacks, &handle);
        const auto refused = [&] {
            receipt->native_owner.reset();
            return std::unexpected{status};
        };
        return status == rhino_status_done ? std::expected<Display_list_registration, rhino_status>{Display_list_registration{handle, std::move(receipt)}} : refused();
    }

    auto handle() const noexcept -> rhino_handle { return handle_; }

    auto releases() const noexcept -> unsigned { return receipt_->releases.load(std::memory_order_relaxed); }

    auto await_release() const noexcept -> unsigned {
        const auto await_main = [&] {
            const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds{5};
            const auto service_source = [&] {
                const auto remaining = std::chrono::duration<double>{deadline - std::chrono::steady_clock::now()}.count();
                return remaining > 0.0 && CFRunLoopRunInMode(kCFRunLoopDefaultMode, remaining, Boolean{1U}) != kCFRunLoopRunFinished;
            };
            while (releases() == 0U && service_source()) {}
            return releases();
        };
        const auto observed = releases();
        return observed == 0U && CFRunLoopGetCurrent() == CFRunLoopGetMain() ? await_main() : observed;
    }

private:
    Display_list_registration(rhino_handle handle, std::shared_ptr<Receipt> receipt) noexcept
        : handle_{handle}, receipt_{std::move(receipt)} {}

    rhino_handle handle_;
    std::shared_ptr<Receipt> receipt_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Work, typename... Arguments>
    requires std::invocable<Work, Arguments...>
auto off_main_thread(Work&& work, Arguments&&... arguments) -> decltype(auto) {
    return std::async(std::launch::async, [&] -> decltype(auto) { return std::invoke(std::forward<Work>(work), std::forward<Arguments>(arguments)...); }).get();
}

}
