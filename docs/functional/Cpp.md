# [CPP]

Functional, expression-oriented C++26: shapes, signatures, decisions, traversals, failures, effects, and derived code.

## [01]-[SHAPES]

Each concept is one owning type: a product of what every state shares, a sum of its states, and refinements entering through one constructor:

```cpp
template <typename Value, auto Holds>
class Refined {
public:
    consteval Refined(Value value) pre(Holds(value))
        : value_{value} {}

    static constexpr auto of(Value value) -> std::optional<Refined> { return Holds(value) ? std::optional{Refined{std::in_place, value}} : std::nullopt; }

    constexpr auto value(this auto&& self) -> auto&& { return std::forward_like<decltype(self)>(self.value_); }

private:
    constexpr Refined(std::in_place_t, Value value)
        : value_{value} {}

    Value value_;
};

inline constexpr auto over = [](auto member, auto step) { return [=](auto record) { return std::invoke(member, record) = std::invoke(step, std::invoke(member, record)), record; }; };
```

- `using Quantity = Refined<int, [](int n) { return n > 0; }>;` takes `Quantity count = 3;`, refuses `-2` while compiling, and `of` reads input
- `enum class Account_id : std::uint64_t {};` is a newtype: `Account_id{42}` builds it, arithmetic refuses it, and `std::to_underlying` reads it
- `Order<State = std::variant<Draft, Placed, Paid>>` holds the runtime sum, and `pay(Order<Placed>, Receipt) -> Order<Paid>` takes a proven state
- `over(&Line::item, over(&Item::price, step))` updates a nested field of a by-value copy, and `views::transform` takes it as one step
- Recursive alternatives hold `std::indirect<T>` and open hierarchies `std::polymorphic<Base>`, values that copy deep and propagate `const`
- Operations sit as hidden friends or in the type's namespace, so argument-dependent lookup finds them and no overload set spans unrelated types

## [02]-[FUNCTIONS]

Functions are constant objects of one polymorphic call operator, written data-first, with data-last and pipeable forms derived:

```cpp
template <typename Step>
struct Pipe : std::ranges::range_adaptor_closure<Pipe<Step>> {
    Step step;

    constexpr auto operator()(auto&& data) const -> std::invoke_result_t<const Step&, decltype(data)> { return std::invoke(step, std::forward<decltype(data)>(data)); }
};

template <auto Direct>
inline constexpr auto dual = [](auto&&... args) {
    if constexpr (std::invocable<decltype(Direct), decltype(args)...>) {
        return std::invoke(Direct, std::forward<decltype(args)>(args)...);
    } else {
        return Pipe{{}, std::bind_back<Direct>(std::forward<decltype(args)>(args)...)};
    }
};
```

- `sum_of = dual<[](auto&& items, auto key) static {...}>` runs `sum_of(items, key)`, and `sum_of(key)` returns a `Pipe` that `|` composes
- Operations are `inline constexpr` lambdas, as templates and overload sets are no values, and `std::bind_back<f>` takes one with no captures
- Callables enter as `std::invocable<Item> auto` to inline, `std::function_ref<R(Item) const>` to borrow, or `std::move_only_function` to own
- Positional arguments become one aggregate named at the call (`find(items, {.ceiling = 50.0, .limit = 3})`), results one named product
- `optional` and `expected` share `transform` and `and_then`, so `[=](auto held) { return std::move(held).transform(step); }` lifts over both

## [03]-[BRANCHING]

Branches become sums folded exhaustively, predicates composed as values, and guards chained as outcomes:
- `template <typename... Arms> struct Overloaded : Arms... { using Arms::operator()...; };` joins lambdas into one visitor value
- `payment.visit<double>(Overloaded{arms...})` fixes one result, and no arm takes `auto`, so a new alternative breaks each fold until it gains an arm
- `every(tests...)` returns `[=](const auto& value) { return (std::invoke(tests, value) && ...); }` over predicates and `bool` members alike
- `require(holds, error)` returns `std::expected<void, E>`, so guards chain as `require(a, e1).and_then(next)` in place of early returns
- Flags enter as `std::cw<Mode::exact>`, so `if constexpr (mode == Mode::exact)` selects while compiling and each call names its mode
- Conditional operators stay the final form of a binary choice of values, and `ranges::min`, `max`, and `clamp` replace comparing ones

## [04]-[ITERATION]

Each loop shape has a fold, view, or recursion scheme naming what its body leaves implicit:

```cpp
inline constexpr auto total = [](this const auto& self, const Line& line) -> double {
    return line.visit(Overloaded{
        [](const Item& item) { return item.price * item.quantity; },
        [&](const std::indirect<Bundle>& bundle) { return (1.0 - bundle->rate) * std::ranges::fold_left(bundle->lines | std::views::transform(self), 0.0, std::plus{}); },
    });
};
```

- `Line` is `std::variant<Item, std::indirect<Bundle>>` and `Bundle` holds `std::vector<Line> lines`, so `self` folds the tree with no helper
- Accumulator -> `fold_left(r, State{}, step)`, `fold_left_first` with no identity, `fold_right`, or `fold_left_with_iter` keeping the end
- Successive states -> `flux::ref(r).scan(f, init)`, `prescan(f, init)`, `scan_first(f)`, `flux::unfold(step, seed)`, or `std::generator`
- Counters, parallel arrays, or neighbors -> `views::indices(n)`, `enumerate`, `zip`, `zip_transform`, `pairwise_transform`, `adjacent_transform<N>`
- Batches, windows, strides, key runs, or products -> `chunk(n)`, `slide(n)`, `stride(n)`, `chunk_by(same)`, `cartesian_product`, `concat`
- `break` -> `take_while`, `find_if`, `find_last_if`, or `contains`, and a filter after a costly `transform` -> `views::cache_latest`
- Fixed point -> a `this auto self` lambda ending in `[[clang::musttail]] return self(step, next);`, a guaranteed jump
- `filter`, `drop_while`, and `chunk_by` cache `begin()` and refuse `const` iteration, so functions take views as `auto&&` or by value

## [05]-[FAILURE]

Absence is `std::optional`, expected failure `std::expected`, defects contracts, and exceptions convert once at a boundary:

```cpp
template <typename Decode, std::ranges::input_range Range, typename Outcome = std::remove_cvref_t<std::invoke_result_t<Decode&, std::ranges::range_reference_t<Range>>>>
constexpr auto traverse(Range&& range, Decode decode) {
    return std::ranges::fold_left(range, std::expected<std::vector<typename Outcome::value_type>, typename Outcome::error_type>{}, [&](auto held, auto&& element) {
        return std::move(held).and_then([&](auto values) { return std::invoke(decode, element).transform([&](auto value) { return values.push_back(std::move(value)), std::move(values); }); });
    });
}

template <typename Build, typename Error, typename... Values, typename Result = std::expected<std::invoke_result_t<Build&, Values...>, std::vector<Error>>>
constexpr auto validate(Build build, std::expected<Values, Error>... parts) -> Result {
    auto errors = std::array{(parts ? std::optional<Error>{} : std::optional{parts.error()})...} | std::views::join | std::ranges::to<std::vector>();
    return errors.empty() ? Result{std::invoke(build, *std::move(parts)...)} : std::unexpected{std::move(errors)};
}

template <typename Work, typename Map, typename Outcome = decltype(std::expected<void, std::invoke_result_t<Map&, std::exception_ptr>>{}.transform(std::declval<Work>()))>
constexpr auto catching(Work work, Map map) noexcept -> Outcome try {
    return std::expected<void, typename Outcome::error_type>{}.transform(std::move(work));
} catch (...) {
    return std::unexpected{std::invoke(map, std::current_exception())};
}
```

- `transform` takes total steps, `and_then` failing ones, `transform_error` widens an error into a variant, and `or_else` recovers
- `traverse` decodes nothing past the first failure and is `sequence` given `std::identity{}`, and `validate` joins every error of its parts
- `catching` lifts `work` through `expected<void, E>{}.transform`, so `void` and valued work share it, and `map` reads `std::exception_ptr_cast<E>`
- `pre(whole > 0)`, `post(result : std::isfinite(result))`, and `contract_assert` state defects, and `post` reads only `const` by-value parameters

## [06]-[EFFECTS]

Cores return effects as data, senders describe asynchronous work as values, and dependencies arrive through the receiver's environment:

```cpp
inline constexpr struct Get_catalog : std::forwarding_query_t {
    constexpr auto operator()(const auto& env) const noexcept -> decltype(env.query(*this)) { return env.query(*this); }
} get_catalog{};

auto quote(std::execution::scheduler auto pool, const Order<>& order) {
    namespace ex = std::execution;
    return ex::when_all(ex::starts_on(pool, ex::just(order) | ex::then(subtotal)), ex::read_env(get_catalog) | ex::then(&Catalog::markup)) | ex::then(std::multiplies{});
}
```

- `decide(const Account&, const Event&) -> std::vector<Command>` stays pure, and the shell visits each `Command` alternative with its client
- Shells run `sync_wait(write_env(quote(pool, order), prop{get_catalog, catalog}))`, and only forwarding queries cross adaptors
- `then`, `upon_error`, and `upon_stopped` map one channel, `let_value`, `let_error`, and `let_stopped` continue it with a sender
- `bulk(par, n, f)` calls `f(i, values...)` per index, `spawn(work, scope.get_token())` takes work that cannot fail, and `scope.join()` awaits it
- `task<T, Env>` writes a sender as a coroutine: `co_await` takes a value, and `co_yield with_error{e}` completes by an error
- `std::unique_ptr<T, decltype([](T* held) { release(held); })>` stays pointer-sized, and `std::out_ptr(owned)` fills it from a C out-parameter

## [07]-[DENSITY]

Repeated declarations collapse into one derivation over reflection, annotations, or a structured binding pack:

```cpp
template <typename Enum>
constexpr auto on_enumerator(Enum value, auto arm) {
    template for (constexpr std::meta::info enumerator : std::define_static_array(std::meta::enumerators_of(^^Enum))) {
        if (value == [:enumerator:]) {
            return std::invoke(arm, std::cw<enumerator>);
        }
    }
    std::unreachable();
}

consteval auto named(std::meta::info scope, std::meta::info like) -> std::meta::info {
    auto members = std::meta::is_enum_type(scope) ? std::meta::enumerators_of(scope) : std::meta::nonstatic_data_members_of(scope, std::meta::access_context::unchecked());
    return *std::ranges::find_if(members, [&](std::meta::info member) { return std::meta::identifier_of(member) == std::meta::identifier_of(like); });
}

template <typename Sum, typename Raw>
constexpr auto decode(const Raw& raw) -> Sum {
    return on_enumerator(raw.kind, [&](auto kind) { return Sum{raw.data.[:named(^^decltype(raw.data), kind.value):]}; });
}
```

- `on_enumerator` lifts a runtime enumerator into `std::cw<r>` for arms to splice or name, and boundaries refuse values no enumerator names
- `decode<Sum>(raw)` reads the union member named like its kind, and `[:named(^^Wire, kind.value):]` maps one enumeration onto another
- `enum class Tier { gold [[=Rate{0.1}]] }` keeps a row on its enumerator, read by `extract<Rate>(annotations_of_with_type(e.value, ^^Rate)[0])`
- `const auto& [... fields] = record;` binds members as a pack inside a template, and one fold over `fields...` derives a hash, codec, or merge
- `define_aggregate(^^Columns, specs)` in a `consteval` block derives a structure of arrays, one `std::vector` member per `Item` member

## [08]-[SMELLS]

Each smell sits beside the rebuild that deletes it:

| [INDEX] | [SMELL]                                                    | [REBUILD]                                                            |
| :-----: | :--------------------------------------------------------- | :------------------------------------------------------------------- |
|  [01]   | Near-identical `try` and `catch` wrappers per return shape | One `catching(work, map)` taking the failure mapping                 |
|  [02]   | `switch` per enumerator, or an enumeration library         | `on_enumerator` over identifiers or annotations                      |
|  [03]   | `switch` arms each decoding one union field the same way   | `decode<Sum>(raw)` naming the field from the kind                    |
|  [04]   | Out-parameters filled into mutable locals                  | Returned named product, or `ranges::to<std::inplace_vector<T, N>>()` |
|  [05]   | Loop with `push_back` and an early `return` on failure     | `traverse(range, decode)`                                            |
|  [06]   | Variable reassigned across iterations                      | `fold_left` over a state aggregate, or `scan` over successive states |
|  [07]   | Nested loops with `continue` and early `return`            | `ranges::find_if` over `views::cartesian_product` or `views::join`   |
|  [08]   | Deleted copy and move repeated per pinned type             | One inherited base deleting copy, which suppresses both moves        |
|  [09]   | Lookup, null check, then insert                            | `try_emplace(key, Lazy{make})`, `Lazy` converting on insertion alone |
|  [10]   | `bool` or enumeration parameter switching behavior inside  | `std::cw<mode>` read by `if constexpr`, or one function per mode     |
|  [11]   | Sentinel return (`-1`, `nullptr`, end iterator)            | `std::optional<T&>`, `std::optional<T>`, or `std::expected<T, E>`    |
|  [12]   | `views::transform(&Item::price)` over prvalue elements     | Lambda returning the member by value, as the projection dangles      |
