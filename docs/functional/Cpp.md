# [CPP]

Functional, expression-oriented C++26: shapes, signatures, decisions, traversals, failures, effects, and derived code.

## [01]-[SHAPES]

Declared types hold an invariant a constructor or decoder enforces, name a case consumers visit, or own operations, and every other shape goes:

```cpp
template <typename Value, auto Holds>
class Refined {
public:
    consteval Refined(Value value) pre(Holds(value))
        : value_{value} {}

    static constexpr auto refine = std::views::filter(Holds) | std::views::transform([](auto value) { return Refined{std::in_place, value}; });

    constexpr auto value(this auto&& self) -> auto&& { return std::forward_like<decltype(self)>(self.value_); }

private:
    constexpr Refined(std::in_place_t, Value value)
        : value_{value} {}

    Value value_;
};
```

- `using Quantity = Refined<int, [](int n) { return n > 0; }>;` takes `Quantity count = 3;` and refuses `-2` while compiling
- `inputs | Quantity::refine` keeps each valid input, and `std::optional{raw} | Quantity::refine` holds at most one
- Types read once stay inferred, and restatements derive from their owner: mirrors by `consteval` `define_aggregate`, a variant's kind by `index()`
- Classes differing by a predicate or state become one template, kinds carrying data one `std::variant`, kinds carrying rows one annotated enumeration
- `Order<State = std::variant<Draft, Placed, Paid>>` holds the runtime sum, and `pay(Order<Placed>, Receipt) -> Order<Paid>` takes a proven state
- `enum class Account_id : std::uint64_t {};` is a newtype: `Account_id{42}` builds it, arithmetic refuses it, and `std::to_underlying` reads it
- Recursive alternatives hold `std::indirect<T>` and open hierarchies `std::polymorphic<Base>`, values that copy deep and propagate `const`
- Operations sit as hidden friends or in the type's namespace, so argument-dependent lookup finds them and no overload set spans unrelated types

## [02]-[FUNCTIONS]

Functions are constant objects of one polymorphic call operator, written data-first, with data-last and pipeable forms derived:

```cpp
template <typename... Arms>
struct Overloaded : Arms..., std::ranges::range_adaptor_closure<Overloaded<Arms...>> {
    using Arms::operator()...;
};

template <typename... Arms>
Overloaded(Arms...) -> Overloaded<Arms...>;

template <auto Direct>
inline constexpr Overloaded dual{
    [](auto&&... args)
        requires std::invocable<decltype(Direct), decltype(args)...>
    { return std::invoke(Direct, std::forward<decltype(args)>(args)...); },
    [](auto&&... args) {
        return Overloaded{[... bound = std::forward<decltype(args)>(args)](auto&& data) {
            return std::invoke(Direct, std::forward<decltype(data)>(data), bound...);
        }};
    },
};
```

- `Overloaded` is one overload set and one range adaptor closure, so `visit` takes it as arms and `|` pipes a range into it
- `sum_of = dual<f>` runs `sum_of(items, key)` and `items | sum_of(key)`, as overload resolution prefers the arm constrained on `f` accepting them
- Operations are `inline constexpr` lambdas, as templates and overload sets are no values, and lambdas pass as template arguments
- Callables enter as `std::invocable<Item> auto` to inline, `std::function_ref<R(Item) const>` to borrow, or `std::copyable_function` to own

## [03]-[BRANCHING]

C++26 has no match expression, so branches become sums visited exhaustively, predicates composed as values, and modes resolved by overloads:
- `payment.visit<double>(Overloaded{arms...})` fixes one result, and arms name their alternatives, so a new one breaks each fold until an arm takes it
- Alternatives sharing a body take one arm, `const One_of<Cash, Voucher> auto&`, over `concept One_of = (std::same_as<Value, Cases> || ...)`
- `every(tests...)` returns `[=](const auto& value) { return (std::invoke(tests, value) && ...); }` over predicates and `bool` members alike
- Choices on a `bool` take `?:` (`holds ? std::optional{value} : std::nullopt`), and choices by comparison `ranges::min`, `max`, or `clamp`
- Held `optional` and `expected` values take `transform(arm).value_or(fallback)`, effects one `for (Item& item : found)` over `and_then` steps
- Lookups one arm reads stay inside it (`exact ? find(key).transform(arm).value_or(0) : scan(key)`), as a name above the branch runs them for both
- Behavior per enumerator takes a `switch` returning from every `case` with no `default`, so a new enumerator warns, and ends in `std::unreachable()`
- Modes enter as `std::cw<Mode::exact>`, and overloads taking `std::constant_wrapper<Mode::exact>` select while compiling, so no body tests a flag
- Trusted values meet `pre` contracts and untrusted values decode into `std::expected`, so early returns stay only in handlers refusing an event

## [04]-[ITERATION]

Each loop shape has a fold, view, or recursion scheme naming what its body leaves implicit:

```cpp
inline constexpr auto total = [](this const auto& self, const Line& line) -> double {
    return line.visit(Overloaded{
        [](const Item& item) { return item.price * item.quantity; },
        [&](const std::indirect<Bundle>& bundle) {
            return (1.0 - bundle->rate) * std::ranges::fold_left(bundle->lines | std::views::transform(self), 0.0, std::plus{});
        },
    });
};
```

- `Line` is `std::variant<Item, std::indirect<Bundle>>` and `Bundle` holds `std::vector<Line> lines`, so `self` folds the tree with no helper
- Accumulator -> `fold_left(r, State{}, step)`, `fold_left_first` with no identity, `fold_right`, or `fold_left_with_iter` keeping the end
- Successive states -> `flux::ref(r).scan(f, init)`, `prescan(f, init)`, `scan_first(f)`, `flux::unfold(step, seed)`, or `std::generator`
- Counters, parallel arrays, or neighbors -> `views::indices(n)`, `enumerate`, `zip`, `zip_transform`, `pairwise_transform`, `adjacent_transform<N>`
- Batches, windows, strides, key runs, or products -> `chunk(n)`, `slide(n)`, `stride(n)`, `chunk_by(same)`, `cartesian_product`, `concat`
- `break` -> `take_while`, `find_if`, `find_last_if`, or `contains`, and a filter on a computed value -> `join` over `optional` results of `transform`
- Neighbors of one index -> `std::min(room(i - 1), room(i + 1))`, calls of one lambda testing its own bounds
- Parallel fold -> `std::transform_reduce(std::execution::par_unseq, first, last, init, reduce, map)` with an associative, commutative `reduce`
- `filter`, `drop_while`, and `chunk_by` cache `begin()` and refuse `const` iteration, so functions take views as `auto&&` or by value

## [05]-[FAILURE]

Absence is `std::optional`, failure `std::expected`, defects contracts, and exceptions convert at one boundary, as C++ has no `try` expression:

```cpp
template <typename Decode, std::ranges::input_range Range, typename Outcome = std::invoke_result_t<Decode&, std::ranges::range_reference_t<Range>>>
auto traverse(Range&& range, Decode decode) {
    using Held = std::expected<immer::vector<typename Outcome::value_type>, typename Outcome::error_type>;
    return std::ranges::fold_left(range, Held{}, [&](Held held, auto&& element) {
        return std::move(held).and_then([&](auto values) {
            return std::invoke(decode, element).transform([&](auto value) { return std::move(values).push_back(std::move(value)); });
        });
    });
}

template <typename Work, typename Map, typename Error = std::invoke_result_t<Map&, std::exception_ptr>>
constexpr auto catching(Work work, Map map) noexcept -> decltype(std::expected<void, Error>{}.transform(work)) try {
    return std::expected<void, Error>{}.transform(std::move(work));
} catch (...) {
    return std::unexpected{std::invoke(map, std::current_exception())};
}
```

- `optional` and `expected` take total steps by `transform`, failing ones by `and_then`, recovery by `or_else`, a wider error by `transform_error`
- `traverse` decodes nothing past the first failure, and `immer::vector` appends to an rvalue in place, so the fold copies no prefix
- Folds keeping every error call `or_else` before `and_then` per step, so a failed prefix appends the step's error and a valid one continues
- `catching` lifts `work` through `expected<void, E>{}.transform`, so `void` and valued work share its function-try-block
- `map` reads `std::exception_ptr_cast<E>(caught)`, a `std::optional<const E&>` that `transform` and `value_or` continue
- `pre(whole > 0)`, `post(result : std::isfinite(result))`, and `contract_assert` state defects, and by-value parameters `post` reads must be `const`

## [06]-[EFFECTS]

Cores return effects as data, senders describe asynchronous work as values, and dependencies arrive through the receiver's environment:

```cpp
inline constexpr struct Get_catalog : std::forwarding_query_t {
    constexpr auto operator()(const auto& env) const noexcept -> decltype(env.query(*this)) { return env.query(*this); }
} get_catalog{};

auto quote(std::execution::scheduler auto pool, const Order<>& order) {
    namespace ex = std::execution;
    return ex::when_all(ex::starts_on(pool, ex::just(order) | ex::then(subtotal)), ex::read_env(get_catalog) | ex::then(&Catalog::markup))
           | ex::then(std::multiplies{});
}
```

- `decide(const Account&, const Event&) -> std::vector<Command>` stays pure, and the shell visits each `Command` alternative with its client
- Shells run `this_thread::sync_wait(write_env(quote(pool, order), prop{get_catalog, catalog}))`, and only forwarding queries cross adaptors
- `then`, `upon_error`, and `upon_stopped` map one channel, `let_value`, `let_error`, and `let_stopped` continue it with a sender
- `spawn(work, scope.get_token())` refuses work with an error completion, and `scope.join()` is a sender completing once that work ends
- `task<T, Env>` writes a sender as a coroutine, and `co_yield with_error{e}` completes it by an error its `error_types` lists
- Paired host calls sit in one function taking `std::invocable auto work`, which invokes `work` while a `boost::scope::scope_exit` holds the second
- Owners allocate at construction what their release needs, so release paths are `noexcept` and hold no step that fails
- Conditional writes stay `if (slot != next) { slot = next; }`, as `slot = test ? next : slot` writes either way, and event loops `while (!answer)`
- `std::exchange(slot, next)` reads an old value and writes a new one in one expression, for handoffs, one-time releases, and list walks
- C calls take arrays as `std::array{a, b}.data()`, alive until the full expression ends, and fill the object their caller returns

## [07]-[DENSITY]

Repeated declarations collapse into one derivation over reflection, annotations, or a structured binding pack:

```cpp
template <auto Project, typename Enum>
constexpr auto derive(Enum value) {
    constexpr auto& [... enumerators] = [:std::meta::reflect_constant_array(std::meta::enumerators_of(^^Enum)):];
    static_assert(std::ranges::equal(std::array{std::to_underlying([:enumerators:])...}, std::views::indices(sizeof...(enumerators))));
    static constexpr std::array rows{Project(enumerators)...};
    return rows[std::to_underlying(value)];
}
```

- `derive<Project>` builds one row per enumerator while compiling, `Project` a `consteval` lambda over the enumerator's `std::meta::info`
- Projections returning `identifier_of(e)` name a tier, and ones returning `extract<Rate>(annotations_of_with_type(e, ^^Rate)[0])` read its rate
- `enum class Tier { gold [[=Rate{0.1}]] }` keeps each row on its enumerator, and boundary decoders refuse values no enumerator names
- `const auto& [... fields] = record;` binds members as a pack in a template, folds derive hashes or codecs, and `Record{mix(a, b)...}` blends 2 packs
- `template for` repeats a statement per element of a constant range, the statement form C++ keeps for bodies no fold expression holds

## [08]-[SMELLS]

Each smell sits beside the rebuild that deletes it:

| [INDEX] | [SMELL]                                                        | [REBUILD]                                                              |
| :-----: | :------------------------------------------------------------- | :--------------------------------------------------------------------- |
|  [01]   | Class per refined value or state, `status` field methods test  | `Refined<Value, Holds>` over a predicate, `Order<State>` over a state  |
|  [02]   | Base class with a `kind` field, `dynamic_cast`, or `accept`    | `std::variant` visited by `Overloaded`, `std::polymorphic` when open   |
|  [03]   | Function pointer with a `void*` context, holder field per type | `std::shared_ptr<Base>`, which keeps each object's own deleter         |
|  [04]   | Copy and move members all deleted by name                      | Deleted move constructor and assignment, which delete the copies too   |
|  [05]   | Wrapper class per C handle with a destructor                   | `std::unique_ptr` with a lambda deleter type, filled by `std::out_ptr` |
|  [06]   | `switch` of constants, or a table parallel to the enum         | `derive` over identifiers or annotations                               |
|  [07]   | Loop with `push_back` and an early `return` on failure         | `traverse(range, decode)`                                              |
|  [08]   | Out-parameters filled into mutable locals                      | Returned tuple bound by `auto [...]`, or a `std::inplace_vector`       |
|  [09]   | Sentinel return (`-1`, `nullptr`, end iterator)                | `std::optional<T&>`, `std::optional<T>`, or `std::expected<T, E>`      |
|  [10]   | `views::transform(&Item::price)` over prvalue elements         | Lambda returning the member by value, as the projection dangles        |
|  [11]   | `return *found` on a local `std::optional<T&>`                 | `std::optional<T&>` returned whole, or an iterator's element           |
