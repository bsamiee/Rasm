# [CPP]

Write C++ as expressions over algebraic types. Use [C++](../cpp/Cpp.md) for what the compiler and library support, lifetimes and layout.

## [01]-[SHAPES]

Fields one event sets together are one value, held or absent, so no later line tests whether they agree:

```cpp
struct Key {
    std::uint64_t revision;
    std::array<std::size_t, 2> extent;

    auto operator==(const Key&) const -> bool = default;
};

struct Built {
    Key key;
    std::vector<Stroke> strokes;
};

auto current(std::optional<Built>& held [[clang::lifetimebound]], const Key& key, std::invocable<const Key&> auto build) -> const Built& {
    return held && held->key == key ? *held : held.emplace(key, std::invoke(std::move(build), key));
}
```

- Include every input that can change the result. Pass the key to the builder so it can reuse work done during lookup
- Match key equality to the computation. For floating-point inputs, decide whether signed zeros are equivalent and how to handle NaNs
- Synchronize lookup and use of the returned reference. Finish each borrow before replacing the entry
- Refill exclusive storage with `points_.assign_range(rows)` after its last reader finishes. Lease separate storage for overlapping operations
- Declared types enforce an invariant, name a case, own operations, or name fields a function returns, as `std::pair` and `std::tuple` name none
- `enum class Layer_id : std::uint64_t {};` types each id, units and spaces take a `struct`, clocks `std::chrono`, and a mix of 2 fails to compile
- Fields one state alone uses become an alternative of a `std::variant` beside shared fields
- `struct Nearness { double distance; double depth; auto operator<=>(const Nearness&) const = default; };` orders by 2 measures in one `<`
- `raw_{holds(raw) ? raw : (std::abort(), raw)}` in a `consteval` constructor refuses a literal, and `decode` returns `std::optional<Refined>`
- Objects held by address delete their move constructor with the reason, which deletes both copies (`Region(Region&&) = delete("held by address")`)
- Allocate at construction what a release needs, as a release cannot fail

## [02]-[FUNCTIONS]

Functions take their subject first, then what it cannot supply, and a partial step returns an `optional` its callers continue:
- `borrowed(Value* _Nullable found [[clang::lifetimebound]])` is `found == nullptr ? std::nullopt : std::optional<Value&>{*found}`
- `at(std::span<Row, N> rows, index)` is `index < rows.size() ? std::optional<Row&>{rows[index]} : std::nullopt`, as a hardened `[]` ends the process
- `row_at(t, i)` is `borrowed(t).and_then([i](const Table& held [[clang::lifetimebound]]) { return at(std::span{held.rows}, i); })`, written once
- `rasm-outcomes` holds `borrowed`, `find`, `require`, `present`, `each` and `traverse` in `data/outcomes`, which packages link in place of writing them
- `[[clang::lifetimebound]]` on each parameter a result points into, lambdas included, warns of a temporary or local owner behind it
- Spans enter by value, as a `lifetimebound` `Rows&` refuses a local `std::span`, and a local `optional<T&>` returns whole, as `*found` warns
- Callbacks enter last, by value, as `std::invocable<const Row&> auto make` moved into one call, or `std::invocable<F&, const Row&>` called again
- Use `std::ref` to borrow a callable that outlives every invocation. A `std::function` owns its target, which can itself borrow state
- Values one branch reads stay in its arm or arrive as a callable (`deliver(kind, make)`), as arguments evaluate before their callee tests
- `template <auto Function>` writes one body for N callees or fields (`widest<&Row::width>(rows)`), and `std::cw<Mode::exact>` picks an overload

## [03]-[BRANCHING]

Each decision is a sum visited once, an outcome continued, or one conditional expression:

```cpp
inline constexpr Overloaded decide{
    [](const Idle&, const Pressed& press) static { return Step{.next = Dragging{press.at}, .commands = {Draw{press.at}}}; },
    [](const Dragging& drag, const Released& release) static { return Step{.next = Idle{}, .commands = {Draw{drag.from}, Notify{release.at}}}; },
    [](const Idle& idle, const Released&) static { return Step{.next = idle}; },
    [](const Dragging& drag, const Pressed&) static { return Step{.next = drag}; }
};
```

| [INDEX] | [DECISION]                | [EXPRESSION]                                                              |
| :-----: | :------------------------ | :------------------------------------------------------------------------ |
|  [01]   | Default and its override  | `const T v = c ? b : a;`, `std::min`, `std::max`, or `std::clamp`         |
|  [02]   | Lookup that can miss      | `row_at(t, i).transform(f).value_or(d)`                                   |
|  [03]   | Steps that can refuse     | `require(a, E::a).and_then(g).transform(h)`, `or_else` for another source |
|  [04]   | Tests of one value joined | `(std::invoke(tests, value) && ...)` returned by a lambda holding `tests` |
|  [05]   | Effects a state decides   | `for_each(commands(drag), perform)`, `commands` returning a `std::vector` |
|  [06]   | Value per enumerator      | `switch` returning from each case, `__builtin_verbose_trap` after it      |
|  [07]   | Fallback that allocates   | `held ? *held : build()`, as `value_or` builds it for a present value     |

- `Overloaded` inherits its arms, and refused pairs stand as arms in place of a generic one, so a new alternative fails to compile until one takes it
- Alternatives sharing a body take one arm, `const One_of<Cash, Voucher> auto&`, over `concept One_of = (std::same_as<Value, Cases> || ...)`
- Conditions 2 functions test are an alternative the state lacks, which holds what both read, and one `decide` tests it
- `switch` over an enumeration has no `default`, as `-Wcovered-switch-default` refuses one, and `-Wswitch-enum` names a later enumerator `?:` hides
- Data per enumerator sits in a `constexpr std::array` of rows naming their enumerator, and a `static_assert` compares each with its index

## [04]-[ITERATION]

Traversals name their result through the `std::ranges` or `std::views` member libc++ has, which lacks `chunk`, `slide`, and `cache_latest`:

| [INDEX] | [TRAVERSAL]             | [MEMBER]                                                                                           |
| :-----: | :---------------------- | :------------------------------------------------------------------------------------------------- |
|  [01]   | Accumulator, prefixes   | `fold_left(r, init, step)`, `fold_left_with_iter` keeping the end, `std::transform_exclusive_scan` |
|  [02]   | Counter, pairs          | `indices(n)`, `enumerate(r)`, `zip_transform(f, a, b)`, `indices(a * b)` to `i / b` and `i % b`    |
|  [03]   | Batches, neighbors      | `stride(indices(n), w)` to `s.subspan(i, std::min(w, n - i))`, `adjacent_transform<N>(f)`          |
|  [04]   | Search, key runs        | `find_if`, `find_last_if`, `contains`, `any_of`, `take_while`, `chunk_by(same)`                    |
|  [05]   | Filter, collect, effect | `views::filter`, `ranges::to<std::flat_map<Key, Value>>()`, `for_each`                             |

- Trees fold by `[](this const auto& self, const Line& line) -> double { ... }`, with `views::transform(self)` over the `std::vector<Line>` of an arm
- Nearest is `fold_left_first(hits, std::ranges::min)`, an `optional` empty for no element, where `ranges::min` traps on an empty range
- `transform(decode) | views::join` holds each `optional` while visiting it, where `filter` over a transform decodes again on dereference
- Steps of views, predicates, and folds write nothing outside themselves, as a view runs a step twice or never, and `for_each` holds effects
- `-fexperimental-library` makes `optional` a range, which `views::join` flattens, and `for_each(row_at(t, i), effect)` calls once for a hit
- Worklists and fixed points no member covers are one generic algorithm over `next` that callers pass steps to
- Views that cache their first match can require non-const iteration. Accept such views by value or forwarding reference

## [05]-[FAILURE]

Use `std::optional` for absence and `std::expected` for a result that can fail. Stop at the first failure. Convert exceptions at the boundary.

```cpp
template <std::ranges::input_range Rows, typename Step>
constexpr auto each(Rows&& rows, Step step) {
    auto row = std::ranges::begin(rows);
    const auto last = std::ranges::end(rows);
    decltype(std::invoke(step, *row)) outcome{};
    while (outcome && row != last) {
        outcome = std::invoke(step, *row).transform([&row] { std::ranges::advance(row, 1); });
    }
    return outcome;
}

auto first_refusal(std::span<const Row> rows) -> std::optional<Refusal> {
    auto refusals = rows | std::views::transform(refusal_for) | std::views::join;
    const auto first = refusals.begin();
    return first == refusals.end() ? std::nullopt : std::optional<Refusal>{std::move(*first)};
}

template <typename Refuse, typename Work, typename Error = std::invoke_result_t<Refuse&>>
auto contain(Refuse refuse, Work work) noexcept -> decltype(std::expected<void, Error>{}.transform(work)) try {
    return std::expected<void, Error>{}.transform(work);
} catch (const std::exception& caught) {
    return std::unexpected{std::invoke(refuse, caught)};
} catch (...) {
    return std::unexpected{std::invoke(refuse)};
}
```

- Pass `each` a step returning an assignable `std::expected<void, E>` by value. A failure stops before advancing the input iterator
- Use `fold_left` when consuming every row is intentional. Skipping the step on failure still reads the remaining input
- `refusal_for` returns `std::optional<Refusal>`, `join` holds the active prvalue, and `std::move(*first)` extracts it before `refusals` expires
- `contain` lifts `void` and valued work alike through `transform`, and `refuse` names a cause by overload, one `catch` arm per type it tells apart
- Both `refuse` and construction of the error result must be nonthrowing. Keep the allocation failure path free of allocations
- Decoded values stay private until the whole decode succeeds, and host edits that can fail partway run inside the host's transaction
- `require(holds, refusal)` returns `expected<void, E>` for `transform(build)`, and a lookup returns `expected<reference_wrapper<Row>, E>`
- State a request's conditions as rows of a test and its reason, and refuse with the first broken row in place of one branch per field
- Errors hold an enumerator per cause a caller handles apart (`unsupported`, `failed`), which a boundary maps to its outcome (skip, exit code)
- Unlike parts join as `width.and_then([&](double w) { return label.transform([&](const Text& text) { return Plate{w, text}; }); })`
- `expected` steps return values, as `transform(&Row::width)` yields a reference it refuses, and `optional` keeps `optional<double&>` into its source
- Use `transform` for a plain value and `and_then` for a fallible step. Keep `held ? f(*held) : g()` when only missing input selects `g`
- Defects stop at `__builtin_verbose_trap("<category>", "<reason>")`, named in a debugger's stack, and `std::unreachable()` is undefined when reached

## [06]-[EFFECTS]

Cores return effects as data, and one member runs every host callback through the same entry:

```cpp
auto receive(std::invocable auto decode) noexcept -> void {
    report_(contain(refuse, [&] { std::ranges::for_each(std::invoke(std::move(decode)), [this](const Event& event) { advance(event); }); }));
}

auto advance(const Event& event) -> void {
    auto [next, commands] = std::visit(decide, phase_, event);
    phase_ = std::move(next);
    std::ranges::for_each(commands, std::ref(perform_));
}
```

- Overrides hold one line, `receive([&press] { return pressed_at(press); })`, whose `std::optional<Event>` is empty for an event nothing handles
- `report_` handles success and failure without throwing. Events carry their time so `decide` reads no clock
- Overrides alike but for their body hand one function a callable, `entered(mouse, [&](const Entered& at) { ... })`, and it locks and tests once
- Store the next state and release any mutex before running commands that can re-enter `receive`. Awaited work stays pending until its outcome
- Writes acting on a change test `std::exchange(shown_, next) != next`, which stores and compares in one expression
- Snapshot values or generation-bearing keys before reentrant callbacks. Resolve each key again before borrowing a row after a callback
- Paired host calls sit in one function taking `std::invocable auto work`, where a `boost::scope::scope_exit` holds the second
- Own a C handle with `std::unique_ptr<T, std::constant_wrapper<close>>`, filled by `std::out_ptr`, or by `std::inout_ptr` where the callee frees it
- Read the owner in the next statement, after the temporary pointer adapter has updated it
- Read and release the C outputs defined for the returned status. Preserve failure in `std::expected` and absence in `std::optional`

## [07]-[DENSITY]

Repeated declarations collapse into one derivation over a structured binding pack, a table, or a template parameter:

```cpp
inline constexpr Overloaded each_leaf{
    [](this const auto&, const Scalar auto& leaf, const auto& visit) -> void { std::invoke(visit, leaf); },
    [](this const auto& self, const Choice auto& choice, const auto& visit) -> void { choice.visit([&](const auto& held) { self(held, visit); }); },
    [](this const auto& self, const Sequence auto& rows, const auto& visit) -> void { std::ranges::for_each(rows, [&](const auto& row) { self(row, visit); }); },
    [](this const auto& self, const Record auto& record, const auto& visit) -> void {
        const auto& [... fields] = record;
        (self(fields, visit), ...);
    }
};
```

- `each_leaf(row, visit)` reaches a field added later, which a list misses, and a union fails to compile until decoded to a variant
- `self` is the `Overloaded`, `Choice` tests `valueless_by_exception()`, `Sequence` is a non-`Scalar` range, `Record` a non-`Sequence` aggregate
- Structured binding packs compile in a templated entity alone, so a function of one known type takes `const std::same_as<Rows> auto& rows`
- Clang's analyzer can report binding packs passed to a function or lambda as uninitialized, so walk a record with `template for (const auto& field : record)`
- Derive validation from the member pointers of a decoding table
- `Ts...[I]` and `args...[I]` index a pack in place of `std::tuple_element_t` and `std::get` over a `std::tuple` of it
- `traits(Kind) -> Traits` reads the enumerator table, and `ranges::find(magic_enum::enum_values<Kind>(), host, host_of)` reverses it
- `magic_enum::enum_cast<Kind>(raw)` decodes C input, dropping values outside -128 to 127 without `customize::enum_range`, and `enum_flags_cast` masks
- `std::array{Column{.name = "width", .value = &Row::width}, ...}` drives each reader, members of unlike types taking `std::tuple` and `std::apply`
- Rows state what differs from default member initializers, and members a C struct's row leaves out are zero

Layout is what clang-format writes at 200 columns from the tokens alone, so code is written in that form and never repacked by hand:
- Calls, declarations, braced lists, and enumerations stay on one line while they fit
- Arguments past the limit move together to the next indented line when they fit there, else each argument after the first takes its own line
- Braced lists past the limit break after `{` and before `}`, holding their elements on one indented line or one element per line
- Enumerations past the limit put one enumerator per line
- Lists end without a trailing comma, which pins one element per line
- Branch and loop bodies take braces, qualifiers read `friend static inline constexpr const`, and literals take upper-case suffixes and hex digits

## [08]-[SMELLS]

Each smell names its rebuild:

| [INDEX] | [SMELL]                                                      | [REBUILD]                                                             |
| :-----: | :----------------------------------------------------------- | :-------------------------------------------------------------------- |
|  [01]   | Functions alike but for a member, constant, `const`, or body | `template <auto Member>`, `this auto&& self`, callable argument       |
|  [02]   | Base class with a `kind` field, `dynamic_cast`, or `accept`  | `std::variant` visited by `Overloaded`                                |
|  [03]   | `views::transform(&Item::price)` over prvalue elements       | Lambda returning the member by value, as the projection dangles       |
|  [04]   | `if constexpr` chain on a type, `kind` test in 2 functions   | `Overloaded` arm per concept or alternative                           |
|  [05]   | `using` or `typedef` naming a type that has a name           | Type itself, or a `struct` deriving from it as its own concept        |
|  [06]   | Wrapper, helper, or hand copy of a member                    | Member itself (`std::format("{:?}", text)`), or upstream returning it |
|  [07]   | `for_each` over a conditional, or over one value filtered    | Commands a function returns, or rows filtered by their own member     |
|  [08]   | `held = c ? std::move(held) : build()`                       | `current(held, key, build)` returning a reference                     |
|  [09]   | `const auto _ = save(row)` over an outcome                   | Outcome returned, or both of its arms handled                         |
|  [10]   | `bool read(double& out)`, `-1` or NaN for a missing value    | `std::optional<double>`, or `std::expected` naming the cause          |
|  [11]   | Template parameter or overload every caller fills alike      | Plain function over the type or value callers pass                    |
|  [12]   | `views::iota(0, n)`                                          | `views::indices(n)`                                                   |
|  [13]   | `transform(f) \| filter(has_value)`                          | `transform(f) \| views::join`                                         |
|  [14]   | `return local \| views::transform(f)`                        | `std::move(local) \| ...`, as a `ref_view` dangles                    |
|  [15]   | `handle` read in the call taking `std::out_ptr(handle)`      | Status bound first, `handle` read in the next statement               |
