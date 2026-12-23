# [CPP]

Use expression-oriented C++ in Clang’s C++2d mode. Choose features available in the compiler and its standard library.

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
    return held && held->key == key ? *held : held.emplace(key, std::invoke(std::move(build), key));
}
```

- Keys hold inputs themselves, so a debugger names the one that changed, and a digest stands for inputs of varying length alone
- Keys cost less than their hit saves, hold the inputs their build reads and no others, and hand any work done for them to the build
- Storage refilled per frame is a member taking `points_.assign_range(rows)`, which keeps its capacity where `ranges::to` allocates each time
- Key doubles sit in `std::array`, as `-Wfloat-equal` refuses them as members, and compare as `std::bit_cast` integers where one can be NaN
- Keys share the build's equivalence, as decoding refuses non-finite measures a build rejects and canonicalizes signed zero and NaN
- Declared types enforce an invariant, name a case, own operations, or name fields a function returns, as `std::pair` and `std::tuple` name none
- `enum class Layer_id : std::uint64_t {};` types each id, units and spaces take a `struct`, clocks `std::chrono`, and a mix of 2 fails to compile
- Fields one state alone uses become an alternative of a `std::variant` beside shared fields
- `struct Nearness { double distance; double depth; auto operator<=>(const Nearness&) const = default; };` orders by 2 measures in one `<`
- `raw_{holds(raw) ? raw : (std::abort(), raw)}` in a `consteval` constructor refuses a literal, and `decode` returns `std::optional<Refined>`
- Objects held by address delete both moves, which deletes both copies, and allocate at construction what their release needs, as it cannot fail

## [02]-[FUNCTIONS]

Functions take their subject first, then what it cannot supply, and a partial step returns an `optional` its callers continue:
- `borrowed(Value* _Nullable found [[clang::lifetimebound]])` is `found == nullptr ? std::nullopt : std::optional<Value&>{*found}`
- `at(std::span<Row, N> rows, index)` is `index < rows.size() ? std::optional<Row&>{rows[index]} : std::nullopt`, as a hardened `[]` ends the process
- `row_at(t, i)` is `borrowed(t).and_then([i](const Table& held [[clang::lifetimebound]]) { return at(std::span{held.rows}, i); })`, written once
- `[[clang::lifetimebound]]` on each parameter a result points into, lambdas included, warns of a temporary or local owner behind it
- Spans enter by value, as a `lifetimebound` `Rows&` refuses a local `std::span`, and a local `optional<T&>` returns whole, as `*found` warns
- Callbacks enter last, by value, as `std::invocable<const Row&> auto make` moved into one call, or `std::invocable<F&, const Row&>` called again
- Stateful callbacks enter as `std::ref`, and a `std::function` stores a copyable one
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
- `transform(decode) | views::join` over `optional` results runs `decode` once, where `transform | filter | ranges::to` runs it up to 3 times
- Steps of views, predicates, and folds write nothing outside themselves, as a view runs a step twice or never, and `for_each` holds effects
- `-fexperimental-library` makes `optional` a range, which `views::join` flattens, and `for_each(row_at(t, i), effect)` calls once for a hit
- Worklists and fixed points no member covers are one generic algorithm over `next` that callers pass steps to
- `filter`, `drop_while`, and `chunk_by` cache `begin()` and refuse `const` iteration, so functions take views as `auto&&` or by value

## [05]-[FAILURE]

Use `std::optional` for absence and `std::expected` for a result that can fail. Stop at the first failure. Convert exceptions at the boundary.

```cpp
template <std::ranges::input_range Rows, typename Step, typename Out = std::remove_cvref_t<std::invoke_result_t<Step&, std::ranges::range_reference_t<Rows>>>>
constexpr auto each(Rows&& rows, Step step) -> Out {
    auto&& source = std::forward<Rows>(rows);
    auto row = std::ranges::begin(source);
    const auto last = std::ranges::end(source);
    Out outcome{};
    while (outcome && row != last) {
        outcome = std::invoke(step, *row).and_then([&row](auto&&...) {
            std::ranges::advance(row, 1);
            return Out{};
        });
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
    return std::expected<void, Error>{}.transform([&work] { return std::invoke(work); });
} catch (const std::exception& caught) {
    return std::unexpected{std::invoke(refuse, caught)};
} catch (...) {
    return std::unexpected{std::invoke(refuse)};
}
```

- `each(std::array{parts...}, std::identity{})` returns the first refusal of its parts, and an empty success where each one holds
- Advance only after a successful step. A failed step must leave even a single-pass range at the failed row
- Use `fold_left` when consuming every row is intentional. Skipping the step on failure still reads the remaining input
- `refusal_for` returns `std::optional<Refusal>`, `join` holds the active prvalue, and `std::move(*first)` extracts it before `refusals` expires
- `contain` lifts `void` and valued work alike through `transform`, and `refuse` names a cause by overload, one `catch` arm per type it tells apart
- Foreign entry points convert exceptions through `contain`, with a `refuse` that allocates nothing where failure can mean exhausted memory
- Decoded values stay private until the whole decode succeeds, and host edits that can fail partway run inside the host's transaction
- `require(holds, refusal)` returns `expected<void, E>` for `transform(build)`, and a lookup returns `expected<reference_wrapper<Row>, E>`
- Errors hold an enumerator per cause a caller handles apart (`unsupported`, `failed`), which a boundary maps to its outcome (skip, exit code)
- Unlike parts join as `width.and_then([&](double w) { return label.transform([&](const Text& text) { return Plate{w, text}; }); })`
- `expected` steps return values, as `transform(&Row::width)` yields a reference it refuses, and `optional` keeps `optional<double&>` into its source
- `held ? f(*held) : other` of the same kind is `transform` or `and_then` beside `or_else`, and `held ? f(*held) : 0` is `transform(f).value_or(0)`
- `held ? f(*held) : g()` stays a conditional where both arms return outcomes, as `and_then(f).or_else(g)` also runs `g` on a refusal of `f`
- Steps chained through `and_then` return `answer.transform(f).or_else(g)` in place of `answer ? f(*answer) : g(answer.error())`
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
- `report_` takes the whole outcome, as clang-tidy refuses a dropped one, and an event states its time, so `decide` reads no clock
- Overrides alike but for their body hand one function a callable, `entered(mouse, [&](const Entered& at) { ... })`, and it locks and tests once
- `phase_` takes its next state, any mutex released, ahead of the commands, as one can re-enter `receive`
- Writes acting on a change test `std::exchange(shown_, next) != next`, which stores and compares in one expression
- Host callbacks can free what their caller holds, so a step after one reads copies and finds its row again by id, never by an earlier pointer
- Paired host calls sit in one function taking `std::invocable auto work`, where a `boost::scope::scope_exit` holds the second
- C handles are `std::unique_ptr<T, std::constant_wrapper<close>>`, one pointer wide, filled by `std::out_ptr` and replaced by `std::inout_ptr`
- `std::out_ptr(handle)` and `std::inout_ptr(handle)` store into `handle` as their full-expression ends, so `handle` reads in the next statement
- C calls writing an argument sit in one function returning `std::optional` or `std::expected`, empty when the call refuses, as failure writes none
- Effects a runtime test gates run from its decode, `for_each(borrowed(found), effect)` once for a hit, or `require(holds, E).transform(effect)`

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
- Clang's analyzer can report binding packs passed to a function or lambda as uninitialized, and a decoding table's member pointers derive validation
- `Ts...[I]` and `args...[I]` index a pack in place of `std::tuple_element_t` and `std::get` over a `std::tuple` of it
- `traits(Kind) -> Traits` reads the enumerator table, and `ranges::find(magic_enum::enum_values<Kind>(), host, host_of)` reverses it
- `magic_enum::enum_cast<Kind>(raw)` decodes C input, dropping values outside -128 to 127 without `customize::enum_range`, and `enum_flags_cast` masks
- `std::array{Column{.name = "width", .value = &Row::width}, ...}` drives each reader, members of unlike types taking `std::tuple` and `std::apply`
- Rows state what differs from default member initializers, C struct rows copy a base value, as `-Wmissing-designated-field-initializers` refuses gaps

Layout is what clang-format writes at 200 columns from the tokens alone, so code is written in that form and never repacked by hand:
- Calls, declarations, braced lists, and enumerations stay on one line while they fit
- Arguments past the limit move together to the next indented line when they fit there, else each argument after the first takes its own line
- Braced lists past the limit break after `{` and before `}`, holding their elements on one indented line or one element per line
- Enumerations past the limit put one enumerator per line
- Lists end without a trailing comma, which pins one element per line
- Branch and loop bodies take braces, qualifiers read `friend static inline constexpr const`, and literals take upper-case suffixes and hex digits

## [08]-[SMELLS]

Each smell names its rebuild:

| [INDEX] | [SMELL]                                                          | [REBUILD]                                                             |
| :-----: | :--------------------------------------------------------------- | :-------------------------------------------------------------------- |
|  [01]   | Functions alike but for a member, constant, `const`, or body     | `template <auto Member>`, `this auto&& self`, callable argument       |
|  [02]   | Base class with a `kind` field, `dynamic_cast`, or `accept`      | `std::variant` visited by `Overloaded`                                |
|  [03]   | `views::transform(&Item::price)` over prvalue elements           | Lambda returning the member by value, as the projection dangles       |
|  [04]   | `if constexpr` chain on a type, `kind` test in 2 functions       | `Overloaded` arm per concept or alternative                           |
|  [05]   | `using` or `typedef` naming a type that has a name               | Type itself, or a `struct` deriving from it as its own concept        |
|  [06]   | Wrapper, helper, or hand copy of a member                        | Member itself (`std::format("{:?}", text)`), or upstream returning it |
|  [07]   | `for_each` over a conditional, or over one value filtered        | Commands a function returns, or rows filtered by their own member     |
|  [08]   | `held = c ? std::move(held) : build()`                           | `current(held, key, build)` returning a reference                     |
|  [09]   | `const auto _ = save(row)` over an outcome                       | Outcome returned, or both of its arms handled                         |
|  [10]   | `bool read(double& out)`, `-1` or NaN for a missing value        | `std::optional<double>`, or `std::expected` naming the cause          |
|  [11]   | Template parameter or overload every caller fills alike          | Plain function over the type or value callers pass                    |
|  [12]   | `c ? effect() : skip()`, `(c ? f : skip)(x)`, `c ? f() : void()` | Test decoded to the `optional` its effect reads, run by `for_each`    |
|  [13]   | `views::iota(0, n)`                                              | `views::indices(n)`                                                   |
|  [14]   | `transform(f) \| filter(has_value)`                              | `transform(f) \| views::join`                                         |
|  [15]   | `return local \| views::transform(f)`                            | `std::move(local) \| ...`, as a `ref_view` dangles                    |
|  [16]   | `handle` read in the call taking `std::out_ptr(handle)`          | Status bound first, `handle` read in the next statement               |
