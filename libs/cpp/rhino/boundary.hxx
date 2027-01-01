#pragma once

#include <algorithm>
#include <concepts>
#include <cstddef>
#include <exception>
#include <expected>
#include <functional>
#include <memory>
#include <new>
#include <optional>
#include <ranges>
#include <span>
#include <stdexcept>
#include <tuple>
#include <type_traits>
#include <utility>
#include <vector>

#import <Foundation/NSException.h>
#import <Foundation/NSString.h>
#include <boost/scope/scope_exit.hpp>
#include <os/log.h>

#include "data/outcomes/overloaded.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"

#include "arguments.hxx"
#include "buffers.h"
#include "errors.h"
#include "errors.hxx"
#include "sdk.h"
#include "text.hxx"

namespace rhino::values {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Row, std::derived_from<ON_Geometry> Geometry = ON_Geometry>
struct Geometry_row {
    Row row;
    std::unique_ptr<Geometry> geometry;
};

template <typename Row, std::derived_from<ON_Geometry> Geometry = ON_Geometry>
struct Geometry_rows {
    std::vector<Row> rows{};
    std::vector<std::unique_ptr<Geometry>> geometry{};
};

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
    std::ranges::fill(out, Out{});
    return boundary(
        [&work](Out& held, Lent&... inputs) {
            const data::outcomes::Overloaded store{
                [&held](const Out& value) { held = value; },
                [&held]<typename Value>(std::reference_wrapper<Value> value) { held = std::addressof(value.get()); },
                [&held]<typename Owned>(std::unique_ptr<Owned> value) { held = value.release(); }
            };
            return std::invoke(std::forward<Work>(work), inputs...).transform(store);
        },
        out,
        lent...);
}

// --- [ROWS]

constexpr auto receiver_of(const rhino_rows& rows [[clang::lifetimebound]]) noexcept -> std::optional<const rhino_rows&> {
    return rows.receive == nullptr ? std::nullopt : std::optional<const rhino_rows&>{rows};
}

template <typename Row>
auto send(const rhino_rows& receiver, std::span<const Row> rows, std::optional<std::span<ON_Geometry*>> geometry = std::nullopt) -> std::expected<void, Rhino_error> {
    const auto slots = geometry.value_or(std::span<ON_Geometry*>{});
    const boost::scope::scope_exit kept{[slots] { std::ranges::for_each(slots, std::default_delete<ON_Geometry>{}); }};
    return data::outcomes::require(!geometry || rows.empty() || rows.size() == slots.size(), Rhino_error::mismatched).and_then([&] {
        return receiver.receive == nullptr ? std::expected<void, Rhino_error>{}
                                           : outcome_of(receiver.receive(receiver.context, rows.data(), std::max(rows.size(), slots.size()), slots.empty() ? nullptr : slots.data()));
    });
}

// --- [ANSWERS]

template <std::ranges::contiguous_range Rows>
    requires std::copyable<std::ranges::range_value_t<Rows>>
auto answer(const rhino_rows& receiver, const Rows& rows) -> std::expected<void, Rhino_error> {
    return send(receiver, std::span<const std::ranges::range_value_t<Rows>>{rows});
}

template <typename Row>
    requires std::is_trivially_copyable_v<Row> && (!std::ranges::range<Row>)
auto answer(const rhino_rows& receiver, const Row& row) -> std::expected<void, Rhino_error> {
    return send(receiver, std::span<const Row>{&row, 1U});
}

template <typename Row, std::derived_from<ON_Geometry> Geometry>
auto answer(const rhino_rows& receiver, Geometry_row<Row, Geometry> made) -> std::expected<void, Rhino_error> {
    ON_Geometry* slot = made.geometry.release();
    return send(receiver, std::span<const Row>{&made.row, 1U}, std::span{&slot, 1U});
}

template <typename Row, std::derived_from<ON_Geometry> Geometry>
auto answer(const rhino_rows& receiver, Geometry_rows<Row, Geometry> made) -> std::expected<void, Rhino_error> {
    std::vector<ON_Geometry*> slots;
    slots.reserve(made.geometry.size());
    std::ranges::for_each(made.geometry, [&slots](std::unique_ptr<Geometry>& owned) { slots.push_back(owned.release()); });
    return send(receiver, std::span<const Row>{made.rows}, std::span{slots});
}

template <std::derived_from<ON_Geometry> Geometry>
auto answer(const rhino_rows& receiver, std::vector<std::unique_ptr<Geometry>> made) -> std::expected<void, Rhino_error> {
    return answer(receiver, Geometry_rows<std::byte, Geometry>{.geometry = std::move(made)});
}

auto answer_texts(const rhino_rows& receiver, const std::ranges::input_range auto& texts) -> std::expected<void, Rhino_error> {
    Text_rows units;
    return data::outcomes::traverse(texts, [&units](const auto& text) { return units.try_view(text); }).and_then([&receiver](const std::vector<rhino_text>& rows) { return answer(receiver, rows); });
}

template <typename... Lent, typename Work>
    requires std::invocable<Work, Lent&...> || std::invocable<Work, Text_rows&, Lent&...>
auto boundary(rhino_rows rows, Work&& work, std::optional<Lent&>... lent) noexcept -> rhino_status {
    return boundary(
        [&work](const rhino_rows& receiver, Lent&... held) {
            const auto deliver = [&](auto&&... texts) {
                return std::invoke(std::forward<Work>(work), texts..., held...).and_then([&receiver](auto&& made) { return answer(receiver, std::forward<decltype(made)>(made)); });
            };
            return std::apply(deliver, std::conditional_t<std::invocable<Work, Lent&...>, std::tuple<>, std::tuple<Text_rows>>{});
        },
        receiver_of(rows),
        lent...);
}

}
