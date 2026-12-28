#pragma once

#include <CoreFoundation/CFRunLoop.h>
#include <opennurbs.h>

#include <array>
#include <atomic>
#include <bit>
#include <chrono>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <future>
#include <memory>
#include <ranges>
#include <span>
#include <thread>
#include <type_traits>
#include <utility>
#include <vector>

#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "rhino/identities.h"
#include "rhino/session.h"
#include "rhino/widgets/lists/lists.h"

namespace test {

inline auto new_uuid() -> rhino_uuid { return std::bit_cast<rhino_uuid>(ON_CreateId()); }

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr std::array<std::uint16_t, 3> nul_split_units{u'a', 0U, u'b'};

// --- [TYPES] ---------------------------------------------------------------------------

struct Library_session {
    rhino_uuid product = new_uuid();
    std::unique_ptr<rhino_session, std::constant_wrapper<rhino_session_close>> ownership{};
    rhino_status opened = rhino_session_open(product, std::out_ptr(ownership));
};

class Display_list_registration {
    struct Receipt {
        std::shared_ptr<Receipt> native_owner;
        std::atomic<unsigned> releases{};
    };

public:
    static auto add(const std::unique_ptr<rhino_session, std::constant_wrapper<rhino_session_close>>& session, const rhino_display_list& list)
        -> std::expected<Display_list_registration, rhino_status> {
        auto receipt = std::make_shared<Receipt>();
        receipt->native_owner = receipt;
        const rhino_display_callbacks callbacks{
            .on = [](void*, const rhino_display_event*) static noexcept { return rhino_status_done; },
            .released =
                [](void* context) static noexcept {
                    auto& completed = *static_cast<Receipt*>(context);
                    const auto previous = completed.releases.fetch_add(1U, std::memory_order::relaxed);
                    const auto released = previous == 0U ? std::move(completed.native_owner) : std::shared_ptr<Receipt>{};
                },
            .context = receipt.get(),
            .paint = nullptr,
            .picture = nullptr
        };
        rhino_handle handle{};
        const auto status = rhino_display_list_add(session.get(), &list, callbacks, &handle, nullptr);
        const auto refused = [&] {
            receipt->native_owner.reset();
            return std::unexpected{status};
        };
        return status == rhino_status_done ? std::expected<Display_list_registration, rhino_status>{Display_list_registration{handle, std::move(receipt)}} : refused();
    }

    auto handle() const noexcept -> rhino_handle { return handle_; }

    auto releases() const noexcept -> unsigned { return receipt_->releases.load(std::memory_order::relaxed); }

    template <typename ReadTime = std::constant_wrapper<std::chrono::steady_clock::now>>
        requires std::is_nothrow_invocable_r_v<std::chrono::steady_clock::time_point, const ReadTime&>
    auto await_release(CFTimeInterval timeout = 5.0, const ReadTime& read_time = {}) const noexcept -> unsigned {
        const auto pump = [timeout, &read_time](const auto& count) noexcept {
            const auto start = std::invoke_r<std::chrono::steady_clock::time_point>(read_time);
            auto left = timeout;
            while (count() == 0U && left >= 0.0 && CFRunLoopRunInMode(kCFRunLoopDefaultMode, left, Boolean{1U}) == kCFRunLoopRunHandledSource) {
                const auto now = std::invoke_r<std::chrono::steady_clock::time_point>(read_time);
                left = timeout - std::chrono::duration<CFTimeInterval>{now - start}.count();
            }
            return count();
        };
        return CFRunLoopGetCurrent() == CFRunLoopGetMain() ? pump([held = *this] noexcept { return held.releases(); }) : releases();
    }

private:
    Display_list_registration(rhino_handle handle, std::shared_ptr<Receipt> receipt) noexcept
        : handle_{handle}, receipt_{std::move(receipt)} {}

    rhino_handle handle_;
    std::shared_ptr<Receipt> receipt_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto counting_rows(unsigned& deliveries [[clang::lifetimebound]]) noexcept -> rhino_rows {
    return {.context = &deliveries, .receive = [](void* context, const void*, std::size_t, ON_Geometry**) static noexcept {
                ++*static_cast<unsigned*>(context);
                return rhino_status_done;
            }};
}

template <typename Row, auto Project = std::identity{}, typename Value>
    requires std::convertible_to<std::invoke_result_t<decltype(Project), const Row&>, Value>
constexpr auto collecting_rows(std::vector<Value>& output [[clang::lifetimebound]]) noexcept -> rhino_rows {
    return {.context = &output, .receive = [](void* context, const void* rows, std::size_t count, ON_Geometry**) static {
                const auto batch = std::views::counted(static_cast<const Row*>(rows), static_cast<std::ptrdiff_t>(count));
                static_cast<std::vector<Value>*>(context)->append_range(batch | std::views::transform(Project));
                return rhino_status_done;
            }};
}

consteval auto nul_split_text(std::size_t count) noexcept -> rhino_text {
    const auto prefix = std::span{nul_split_units}.first(count);
    return {.units = prefix.data(), .count = prefix.size()};
}

template <typename Work, typename... Arguments>
    requires std::invocable<Work, Arguments...>
auto off_main_thread(Work&& work, Arguments&&... arguments) -> decltype(auto) {
    std::packaged_task task{[&] -> decltype(auto) { return std::invoke(std::forward<Work>(work), std::forward<Arguments>(arguments)...); }};
    std::jthread{std::ref(task)}.join();
    return task.get_future().get();
}

template <typename Entry, typename... Arguments>
    requires std::invocable<Entry&, const Arguments&...>
auto worker_then_caller(Entry entry, const Arguments&... arguments) -> std::array<rhino_status, 2> {
    return {off_main_thread(entry, arguments...), std::invoke(entry, arguments...)};
}

}
