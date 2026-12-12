# [CPP]

Expression-oriented C++26 that LLVM 23 and Apple clang 21 both compile, so without contracts, reflection, or senders.

## [01]-[SHAPES]

Fields one event sets together are one value, held or absent, so no later line tests whether they agree:

```cpp
struct Key {
    std::uint64_t revision;
    std::array<double, 2> measures;

    auto operator==(const Key&) const -> bool = default;
};

struct Built {
    Key key;
    std::vector<Stroke> strokes;
};

auto current(std::optional<Built>& held [[clang::lifetimebound]], const Key& key, std::invocable<const Key&> auto build) -> const Built& {
    return held && held->key == key ? *held : held.emplace(key, std::invoke(build, key));
}
```

- Keys hold inputs themselves, so a debugger names the one that changed, and a digest stands for inputs of varying length alone
- Rebuilds refilling kept buffers hold a `std::optional<Key>`, reset before the refill and set after, so a throw leaves no key on partial strokes
- Key doubles sit in `std::array`, as `-Wfloat-equal` refuses them as members, and compare as `std::bit_cast` integers where one can be NaN
- Declared types enforce an invariant, name a case, own operations, or name fields a function returns, as `std::pair` and `std::tuple` name none
- Fields one state alone uses become an alternative of a `std::variant` beside shared fields, and one assignment enters a state or clears it
- `struct Nearness { double distance; double depth; auto operator<=>(const Nearness&) const = default; };` orders by 2 measures in one `<`
- `raw_{(holds(raw) ? void() : std::abort(), raw)}` in a `consteval` constructor refuses a literal, and `decode` returns `std::optional<Refined>`
- Objects held by address delete both moves, which deletes both copies, and allocate at construction what their release needs, as it cannot fail

## [02]-[FUNCTIONS]

Functions take their subject first, then what it cannot supply, and a partial step returns an `optional` its callers continue:
- `borrowed(Value* _Nullable found [[clang::lifetimebound]])` is `found == nullptr ? std::nullopt : std::optional<Value&>{*found}`
- `at(std::span<Row, N> rows, index)` is `index < rows.size() ? std::optional<Row&>{rows[index]} : std::nullopt`, as a hardened `[]` ends the process
- `row_at(t, i)` is `borrowed(t).and_then([i](const Table& held [[clang::lifetimebound]]) { return at(std::span{held.rows}, i); })`, written once
- `[[clang::lifetimebound]]` on each parameter a result points into, lambdas included, warns of a temporary or local owner behind it
- Spans enter by value, as a `lifetimebound` `Rows&` refuses a local `std::span`, and a local `optional<T&>` returns whole, as `*found` warns
- Callbacks enter last, by value (`std::invocable<const Row&> auto visit`), a stateful one as `std::ref`, and a `std::function` stores a copyable one
- Values one branch reads stay in its arm or arrive as a callable (`deliver(kind, make)`), as arguments evaluate before their callee tests
- `template <auto Function>` writes one body for N callees or fields (`widest<&Row::width>(rows)`), and a `std::integral_constant` picks an overload

## [03]-[BRANCHING]

Bodies hold no statement that chooses, as each decision is a sum visited once, an outcome continued, or one conditional expression:

```cpp
inline constexpr Overloaded decide{
    [](const Idle&, const Pressed& press) { return Step{.next = Dragging{press.at}, .commands = {Draw{press.at}}}; },
    [](const Dragging& drag, const Released& release) { return Step{.next = Idle{}, .commands = {Draw{drag.from}, Notify{release.at}}}; },
    [](const Idle& idle, const Released&) { return Step{.next = idle}; },
    [](const Dragging& drag, const Pressed&) { return Step{.next = drag}; },
};
```

| [INDEX] | [DECISION]                | [EXPRESSION]                                                              |
| :-----: | :------------------------ | :------------------------------------------------------------------------ |
|  [01]   | Default and its override  | `const T v = c ? b : a;`, `std::min`, `std::max`, or `std::clamp`         |
|  [02]   | Lookup that can miss      | `row_at(t, i).transform(f).value_or(d)`                                   |
|  [03]   | Steps that can refuse     | `require(a, E::a).and_then(g).transform(h)`, `or_else` for another source |
|  [04]   | Tests of one value joined | `(std::invoke(tests, value) && ...)` returned by a lambda holding `tests` |
|  [05]   | Effect that can be absent | `std::optional<Command>` or a list of them, which the caller performs     |

- `Overloaded` inherits its arms, and refused pairs stand as arms in place of a generic one, so a new alternative fails to compile until one takes it
- Alternatives sharing a body take one arm, `const One_of<Cash, Voucher> auto&`, over `concept One_of = (std::same_as<Value, Cases> || ...)`
- Conditions 2 functions test are an alternative the state lacks, which holds what both read, and one `decide` tests it
- Behavior per enumerator is a `switch` returning from each `case` with no `default`, so `-Wswitch` names a missing one, ending in a trap for a cast

## [04]-[ITERATION]

Traversals name their result through the `std::ranges` or `std::views` member both compilers have, unlike `enumerate`, `chunk`, `slide`, and `stride`:

| [INDEX] | [TRAVERSAL]           | [MEMBER]                                                                                              |
| :-----: | :-------------------- | :---------------------------------------------------------------------------------------------------- |
|  [01]   | Accumulator, prefixes | `fold_left(r, init, step)`, `fold_left_with_iter` keeping the end, `std::transform_exclusive_scan`    |
|  [02]   | Counter, pairs        | `indices(n)`, `zip(indices(n), r)`, `zip_transform(f, a, b)`, `indices(a * b)` to `i / b` and `i % b` |
|  [03]   | Batches, neighbors    | `indices((n + w - 1) / w)` to `s.subspan(i * w, std::min(w, n - i * w))`, `adjacent_transform<N>(f)`  |
|  [04]   | Search, key runs      | `find_if`, `find_last_if`, `contains`, `any_of`, `take_while`, `chunk_by(same)`                       |
|  [05]   | Edit, collect, effect | `std::erase_if`, `partition`, `append_range`, `ranges::to<std::flat_map<Key, Value>>()`, `for_each`   |

- Trees fold by `[](this const auto& self, const Line& line) -> double { ... }`, with `views::transform(self)` over the `std::vector<Line>` of an arm
- Nearest folds into `std::optional<Hit>{}` by `!held || next < *held ? next : held`, as `nullopt` sorts lowest and `ranges::min` traps on no element
- `transform(decode) | views::join` over `optional` results runs `decode` once, where `transform | filter | ranges::to` runs it up to 3 times
- `-fexperimental-library` makes `optional` a range, which `views::join` flattens and `for_each(row_at(t, i), effect)` visits
- Worklists and fixed points no member covers are one generic algorithm over `next`, and callers pass steps to it in place of their own loop
- Apple clang iterates no `vector` or `span` of `std::expected`, while a `std::array` of them and a `transform` yielding them compile
- `filter`, `drop_while`, and `chunk_by` cache `begin()` and refuse `const` iteration, so functions take views as `auto&&` or by value
- Code run per frame refills one vector through `assign_range`, as `ranges::to` allocates each time

## [05]-[FAILURE]

Absence is `std::optional`, an expected failure `std::expected`, one function stops at a refusal, and one converts exceptions:

```cpp
template <std::ranges::forward_range Rows, typename Check>
constexpr auto each(const Rows& rows, Check check) {
    const auto refused = std::ranges::find_if(rows, [&check](const auto& row) { return !std::invoke(check, row).has_value(); });
    return refused == std::ranges::end(rows) ? decltype(auto(std::invoke(check, *refused))){} : std::invoke(check, *refused);
}

template <std::ranges::sized_range Rows, typename Decode, typename Out = std::invoke_result_t<Decode&, std::ranges::range_reference_t<const Rows>>>
constexpr auto traverse(const Rows& rows, Decode decode) -> std::expected<std::vector<typename Out::value_type>, typename Out::error_type> {
    std::vector<typename Out::value_type> values;
    values.reserve(std::ranges::size(rows));
    const auto append = [&values](auto value) { values.push_back(std::move(value)); };
    return each(rows, [&](const auto& row) { return std::invoke(decode, row).transform(append); }).transform([&] { return std::move(values); });
}

template <typename Refuse, typename Work, typename Error = std::invoke_result_t<Refuse&>>
auto catching(Refuse refuse, Work work) noexcept -> decltype(std::expected<void, Error>{}.transform(work)) try {
    return std::expected<void, Error>{}.transform(std::move(work));
} catch (const std::exception& caught) {
    return std::unexpected{std::invoke(refuse, caught)};
} catch (...) {
    return std::unexpected{std::invoke(refuse)};
}
```

- `each(std::array{parts...}, std::identity{})` returns the first refusal of its parts, and an empty success where each one holds
- `each` runs `check` twice on a refused row, so checks and decoders are pure, and effects on a row sit in a continuation it accepts
- `fold_left` over `std::expected<State, E>` moves its state every step, so it fits small states and `traverse` fills one vector in place
- `catching` lifts `void` and valued work alike through `transform`, and `refuse` names a cause by overload, one `catch` arm per type it tells apart
- `require(holds, refusal)` returns `expected<void, E>` for `transform(build)`, and a lookup returns `expected<reference_wrapper<Row>, E>`
- Unlike parts join as `width.and_then([&](double w) { return label.transform([&](const Text& text) { return Plate{w, text}; }); })`
- Steps return values, or `optional<T&>` in `and_then`, as `transform(&Row::width)` yields a reference `expected` and Apple clang's `optional` refuse
- Defects stop at `__builtin_verbose_trap("<category>", "<reason>")`, named in a debugger's stack, where `std::unreachable()` returns a wrong answer

## [06]-[EFFECTS]

Cores return effects as data, and one member runs every host callback through the same entry:

```cpp
auto receive(std::invocable auto decode) noexcept -> void {
    report_(catching(refuse, [&] { std::ranges::for_each(std::invoke(decode), [this](const Event& event) { advance(event); }); }));
}

auto advance(const Event& event) -> void {
    auto [next, commands] = std::visit(decide, phase_, event);
    phase_ = std::move(next);
    std::ranges::for_each(commands, std::ref(perform_));
}
```

- Overrides hold one line, `receive([&press] { return pressed_at(press); })`, whose `std::optional<Event>` is empty for an event nothing handles
- `report_` takes the whole outcome, as clang-tidy refuses a dropped one, and an event states its time, so `decide` reads no clock
- Overrides alike but for their body hand one function a callable, `entered(mouse, [&](const Entered& at) { ... })`, and it locks and tests once
- `phase_` takes its next state, any mutex released, ahead of the commands, as one can re-enter `receive`
- Writes that act on a change read `std::exchange(slot, next) != next`, which writes and answers in one expression
- Paired host calls sit in one function taking `std::invocable auto work`, where a `boost::scope::scope_exit` holds the second
- C handles are `std::unique_ptr<T, Releases<Close>>`, one pointer wide over `template <auto Close> struct Releases`, filled by `std::out_ptr(handle)`
- C calls writing an argument take one function, `double out{}; return read(raw, &out) ? std::optional{out} : std::nullopt;`, as failure writes none

## [07]-[DENSITY]

Repeated declarations collapse into one derivation over a binding pack, a table, or a template parameter:

```cpp
inline constexpr Overloaded each_leaf{
    [](this const auto&, const Scalar auto& leaf, const auto& visit) -> void { std::invoke(visit, leaf); },
    [](this const auto& self, const Choice auto& choice, const auto& visit) -> void { choice.visit([&](const auto& held) { self(held, visit); }); },
    [](this const auto& self, const std::ranges::input_range auto& rows, const auto& visit) -> void {
        std::ranges::for_each(rows, [&](const auto& row) { self(row, visit); });
    },
    [](this const auto& self, const Record auto& record, const auto& visit) -> void {
        const auto& [... fields] = record;
        [&](const auto&... held) { (self(held, visit), ...); }(fields...);
    },
};
```

- `each_leaf(row, visit)` reaches a field added later, which a list misses, and a union fails to compile until decoded to a variant
- `self` is the whole `Overloaded`, `Choice` tests `valueless_by_exception()`, and `Record` is an aggregate and no `input_range`, so one arm fits each
- Packs pass through a lambda, as clang-analyzer reads a fold over bindings as uninitialized, and one `visit` fills one vector in place of N joined
- `traits(Kind) -> Traits` holds a row per enumerator in one `switch`, and `ranges::find(magic_enum::enum_values<Kind>(), host, host_of)` reverses it
- `magic_enum::enum_cast<Kind>(raw)` decodes C input, and values outside -128 to 127 drop silently without `customize::enum_range` or `as_flags<>`
- `std::array{Column{.name = "width", .value = &Row::width}, ...}` drives each reader, members of unlike types taking `std::tuple` and `std::apply`
- Rows with default member initializers state what differs, and rows of C structs copy one base value, as a designated list must name every C field

## [08]-[SMELLS]

Each smell names its rebuild:

| [INDEX] | [SMELL]                                                      | [REBUILD]                                                       |
| :-----: | :----------------------------------------------------------- | :-------------------------------------------------------------- |
|  [01]   | Functions alike but for a member, constant, `const`, or body | `template <auto Member>`, `this auto&& self`, callable argument |
|  [02]   | Base class with a `kind` field, `dynamic_cast`, or `accept`  | `std::variant` visited by `Overloaded`                          |
|  [03]   | `views::transform(&Item::price)` over prvalue elements       | Lambda returning the member by value, as the projection dangles |
|  [04]   | `if constexpr` chain on a type, `kind` test in 2 functions   | `Overloaded` arm per concept or alternative                     |
|  [05]   | `using` or `typedef` naming a type that has a name           | Type itself, or a `struct` deriving from it as its own concept  |
|  [06]   | Wrapper or helper one caller reads, hand copy of a member    | Body at its caller, member itself (`std::format("{:?}", text)`) |
