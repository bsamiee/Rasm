#pragma once

#include <algorithm>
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
#include <optional>
#include <ranges>
#include <span>
#include <thread>
#include <type_traits>
#include <utility>
#include <vector>

#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFRunLoop.h>
#include <dispatch/dispatch.h>
#include <opennurbs.h>

#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "rhino/identities.h"
#include "rhino/session.h"
#include "rhino/widgets/lists/display_lists.h"

namespace test {

// --- [VALUES] --------------------------------------------------------------------------

template <typename Callbacks>
inline constexpr Callbacks ignored_callbacks{.on = [](void*, const auto*) static noexcept { return rhino_status_done; }, .released = [](void*) static noexcept {}, .context = nullptr};

inline constexpr std::array<std::uint16_t, 3> nul_split_units{u'a', 0U, u'b'};

inline constexpr rhino_handle populated_handle{.index = 1U, .generation = 2U, .pool = 3U};

// --- [SESSIONS] ------------------------------------------------------------------------

inline auto new_uuid() -> rhino_uuid { return std::bit_cast<rhino_uuid>(ON_CreateId()); }

inline auto open_session(rhino_uuid product = new_uuid()) {
    std::unique_ptr<rhino_session, std::constant_wrapper<rhino_session_close>> session;
    const auto status = rhino_session_open(product, std::out_ptr(session));
    return data::outcomes::require(status == rhino_status_done, status).transform([&session] { return std::move(session); });
}

auto await_main_loop(std::invocable auto now, std::predicate auto complete) -> bool {
    const auto start = now();
    const auto deadline = start + std::chrono::seconds{5};
    data::outcomes::walk(start, [&](auto current) -> std::optional<decltype(current)> {
        const auto remaining = std::chrono::duration<double>{deadline - current}.count();
        return !complete() && remaining > 0.0 && CFRunLoopRunInMode(kCFRunLoopDefaultMode, remaining, Boolean{1U}) != kCFRunLoopRunFinished ? std::optional{now()} : std::nullopt;
    });
    return complete();
}

inline auto drain_main_queue() -> bool {
    __block bool reached = false;
    dispatch_async(dispatch_get_main_queue(), ^{
        reached = true;
    });
    return await_main_loop(std::chrono::steady_clock::now, ^{
        return reached;
    });
}

// --- [TYPES] ---------------------------------------------------------------------------

class Display_list_registration {
public:
    static auto add(const decltype(open_session())::value_type& session, const rhino_display_list& list = {.scale = 1.0}) -> std::expected<Display_list_registration, rhino_status> {
        auto receipt = std::make_shared<Receipt>();
        receipt->native_owner = receipt;
        const rhino_display_callbacks callbacks{
            .on = ignored_callbacks<rhino_display_callbacks>.on,
            .released =
                [](void* context) static noexcept {
                    auto& completed = *static_cast<Receipt*>(context);
                    const auto previous = completed.releases.fetch_add(1U, std::memory_order::relaxed);
                    const auto released = previous == 0U ? std::move(completed.native_owner) : std::shared_ptr<Receipt>{};
                },
            .context = receipt.get()
        };
        rhino_handle handle{};
        const auto status = rhino_display_list_add(session.get(), &list, callbacks, &handle, nullptr);
        return data::outcomes::require(status == rhino_status_done, [&] {
            receipt->native_owner.reset();
            return std::unexpected{status};
        }).transform([&] { return Display_list_registration{handle, std::move(receipt)}; });
    }

    auto handle() const noexcept -> rhino_handle { return handle_; }

    auto releases() const noexcept -> unsigned { return receipt_->releases.load(std::memory_order::relaxed); }

    auto await_release() const noexcept -> unsigned {
        return await_main_loop(std::chrono::steady_clock::now, [this] noexcept { return releases() != 0U; }) ? releases() : 0U;
    }

private:
    struct Receipt {
        std::shared_ptr<Receipt> native_owner;
        std::atomic<unsigned> releases{};
    };

    rhino_handle handle_;
    std::shared_ptr<Receipt> receipt_;

    Display_list_registration(rhino_handle handle, std::shared_ptr<Receipt> receipt) noexcept
        : handle_{handle}, receipt_{std::move(receipt)} {}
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

template <typename Row, std::invocable<const Row&, std::unique_ptr<ON_Geometry>> Receiver>
auto taking_geometry(Receiver& output [[clang::lifetimebound]]) noexcept -> rhino_rows {
    return {.context = &output, .receive = [](void* context, const void* rows, std::size_t count, ON_Geometry** geometry) static {
                const auto length = static_cast<std::ptrdiff_t>(count);
                const auto pieces = std::views::zip(std::views::counted(static_cast<const Row*>(rows), length), std::views::counted(geometry, length));
                std::ranges::for_each(pieces, [context](auto&& piece) {
                    auto& [row, slot] = piece;
                    std::invoke(*static_cast<Receiver*>(context), row, std::unique_ptr<ON_Geometry>{std::exchange(slot, nullptr)});
                });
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
