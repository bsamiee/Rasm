#pragma once

#include <algorithm>
#include <concepts>
#include <functional>
#include <optional>
#include <ranges>
#include <type_traits>
#include <utility>

#include "borrowed.hxx"
#include "overloaded.hxx"

namespace data::outcomes {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Table, typename Key>
concept Keyed = requires(Table& table, const Key& key) {
    { table.find(key) == table.end() } -> std::same_as<bool>;
    table.find(key)->second;
} && !std::predicate<const Key&, std::ranges::range_reference_t<Table>>;

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Table, typename Key>
    requires Keyed<Table, Key>
constexpr auto find(Table& table [[clang::lifetimebound]], const Key& key) {
    return borrowed(table.find(key), table.end()).transform([](auto&& entry [[clang::lifetimebound]]) static -> auto& { return std::forward<decltype(entry)>(entry).second; });
}

template <std::ranges::view Rows, typename Sought, typename Projection = std::identity>
    requires std::ranges::input_range<Rows> && (std::ranges::borrowed_range<Rows> || !std::is_reference_v<std::ranges::range_reference_t<Rows>>)
constexpr auto find(Rows rows, const Sought& sought, Projection projection = {}) -> std::optional<std::ranges::range_reference_t<Rows>> {
    const Overloaded answers{[&sought](auto&& held)
            requires std::predicate<const Sought&, decltype(held)>
        { return std::invoke(sought, std::forward<decltype(held)>(held)); },
        [&sought](auto&& held) { return std::ranges::equal_to{}(std::forward<decltype(held)>(held), sought); }};
    return borrowed(std::ranges::find_if(rows, answers, std::move(projection)), std::ranges::end(rows));
}

template <std::ranges::input_range Rows, typename Sought, typename Projection = std::identity>
    requires(!Keyed<Rows, Sought> && (!std::ranges::view<std::remove_cv_t<Rows>> || (!std::ranges::borrowed_range<Rows> && std::is_reference_v<std::ranges::range_reference_t<Rows>>)))
constexpr auto find(Rows& rows [[clang::lifetimebound]], const Sought& sought, Projection projection = {}) -> std::optional<std::ranges::range_reference_t<Rows>> {
    return find(std::ranges::ref_view{rows}, sought, std::move(projection));
}

}
