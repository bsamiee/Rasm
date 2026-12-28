#pragma once

#import <Foundation/NSException.h>
#import <Foundation/NSString.h>
#include <os/log.h>

#include <algorithm>
#include <concepts>
#include <exception>
#include <expected>
#include <functional>
#include <new>
#include <optional>
#include <ranges>
#include <span>
#include <stdexcept>
#include <type_traits>
#include <utility>

#include "buffers.h"
#include "errors.h"
#include "errors.hpp"
#include "sdk.h"

namespace rhino::values {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [EXCEPTIONS]

template <std::invocable<rhino_status> Recover, std::invocable Operation>
auto unpooled_catch(Recover&& recover, Operation&& operation) noexcept -> std::invoke_result_t<Operation> try {
    return std::invoke(std::forward<Operation>(operation));
} catch (NSException* __unsafe_unretained caught) {
    os_log_error(OS_LOG_DEFAULT, "%{public}@: %{public}@", caught.name, caught.reason);
    return std::invoke(std::forward<Recover>(recover), rhino_status_failed);
} catch (const std::bad_expected_access<Rhino_error>& refused) {
    return std::invoke(std::forward<Recover>(recover), status_of(refused.error()));
} catch (const std::bad_alloc&) {
    os_log_error(OS_LOG_DEFAULT, "out of memory");
    return std::invoke(std::forward<Recover>(recover), rhino_status_out_of_memory);
} catch (const std::length_error& caught) {
    os_log_error(OS_LOG_DEFAULT, "%{private}@", @(caught.what()));
    return std::invoke(std::forward<Recover>(recover), rhino_status_out_of_range);
} catch (const std::exception& caught) {
    os_log_error(OS_LOG_DEFAULT, "%{private}@", @(caught.what()));
    return std::invoke(std::forward<Recover>(recover), rhino_status_failed);
} catch (...) {
    os_log_error(OS_LOG_DEFAULT, "exception of an unknown type");
    return std::invoke(std::forward<Recover>(recover), rhino_status_failed);
}

template <std::invocable<rhino_status> Recover, std::invocable Operation>
auto pooled_catch(Recover&& recover, Operation&& operation) noexcept -> std::invoke_result_t<Operation> {
    @autoreleasepool {
        return unpooled_catch(std::forward<Recover>(recover), std::forward<Operation>(operation));
    }
}

template <std::invocable Operation>
auto contain(Operation&& operation) noexcept -> void {
    pooled_catch([](rhino_status) static noexcept {}, [&operation] { std::invoke_r<void>(std::forward<Operation>(operation)); });
}

template <std::invocable Fallback, std::invocable Operation>
    requires std::convertible_to<std::invoke_result_t<Fallback>, std::invoke_result_t<Operation>>
auto contain(Fallback&& fallback, Operation&& operation) noexcept -> std::invoke_result_t<Operation> {
    return pooled_catch([&fallback](rhino_status) -> std::invoke_result_t<Operation> { return std::invoke(std::forward<Fallback>(fallback)); }, std::forward<Operation>(operation));
}

template <typename Fallback, std::invocable Operation>
    requires(!std::invocable<Fallback>) && std::convertible_to<Fallback, std::invoke_result_t<Operation>>
auto contain(Fallback&& fallback, Operation&& operation) noexcept -> std::invoke_result_t<Operation> {
    return pooled_catch([&fallback](rhino_status) -> std::invoke_result_t<Operation> { return std::forward<Fallback>(fallback); }, std::forward<Operation>(operation));
}

// --- [ENTRIES]

template <typename... Lent, std::invocable<Lent&...> Work>
auto boundary(Work&& work, std::optional<Lent&>... lent) noexcept -> rhino_status {
    return pooled_catch(std::identity{}, [&] { return (lent && ...) ? status_of(std::invoke(std::forward<Work>(work), *lent...)) : rhino_status_invalid; });
}

template <typename Out, typename... Lent, std::invocable<Lent&...> Work>
    requires std::is_trivially_copyable_v<Out>
auto boundary(std::optional<Out&> out, Work&& work, std::optional<Lent&>... lent) noexcept -> rhino_status {
    return pooled_catch(std::identity{}, [&] {
        return out
            .transform([&](Out& held) {
                held = Out{};
                return (lent && ...) ? status_of(std::invoke(std::forward<Work>(work), *lent...), held) : rhino_status_invalid;
            })
            .value_or(rhino_status_invalid);
    });
}

// --- [ROWS]

constexpr auto receiver_of(const rhino_rows& rows [[clang::lifetimebound]]) noexcept -> std::optional<const rhino_rows&> {
    return rows.receive == nullptr ? std::nullopt : std::optional<const rhino_rows&>{rows};
}

template <typename Row>
auto send(const rhino_rows& receiver, std::span<const Row> rows, std::span<ON_Geometry*> geometry) -> std::expected<void, Rhino_error> {
    return receiver.receive == nullptr
               ? std::expected<void, Rhino_error>{}
               : outcome_of(receiver.receive(receiver.context, static_cast<const void*>(rows.data()), std::max(rows.size(), geometry.size()), geometry.empty() ? nullptr : geometry.data()));
}

auto deliver(const rhino_rows& receiver, std::ranges::contiguous_range auto&& rows) -> void {
    const std::span held{rows};
    send(receiver, std::span<const typename decltype(held)::value_type>{held}, {}).value();
}

}
