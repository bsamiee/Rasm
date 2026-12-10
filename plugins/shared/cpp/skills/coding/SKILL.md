---
name: coding
description: "Use when writing or reviewing C++, covering algebraic types, function objects, range pipelines, std::expected outcomes, and boundary design"
---

# [CPP_CODING]

Code treats each core library as part of the language:
- Sequence pipelines: `flux`
- Scope cleanup and resource guards: `boost::scope`
- Compile-time patterns and grammars: `ctre`, `lexy`
- Reflected text codecs: `glaze`
- Structured concurrency: `stdexec`
- Enumeration flag metadata: `magic_enum`
- Persistent snapshots: `immer`

[REFERENCES]:
- [01]-[CONCURRENCY](references/concurrency.md): Senders, cooperative cancellation, atomic ordering, and snapshot publication
- [02]-[METAPROGRAMMING](references/metaprogramming.md): Concepts, structured binding packs, static reflection, and enumeration derivation
- [03]-[BOUNDARIES](references/boundaries.md): Text codecs, compile-time pattern matching, formatting, and checkpoints
- [04]-[NUMERICS](references/numerics.md): Checked and saturating math, bit operations, floating-point contracts, and unit types

Use `cpp:memory` for data layout, containers, allocators, views, SIMD kernels, and binary formats, `cpp:build` for CMake, vcpkg, presets, and checks, `cpp:interoperability` for C APIs and Objective-C++, `cpp:metal` for Metal shaders and host encoders, `cpp:debugging` for runtime failures and crash reports, and `cpp:unreal` for Unreal Engine modules.

## [01]-[FUNCTIONS]

Signatures state every accepted input in parameters and every outcome in a trailing return type, which templates deduce from their body:
- Take the subject first, then only arguments the subject cannot supply
- Take compile-time modes as overloads on `std::constant_wrapper<Mode::exact>`, which callers select through `std::cw<Mode::exact>`
- Constrain `bool` overloads with `template <std::same_as<bool> Flag>` so string literals never convert to `bool`
- Mark pure functions `constexpr`, compile-time constructors and tables `consteval`, and non-failing boundaries `noexcept`
- Bind ignored structured-binding elements to `_`
- Collapse members differing in a constant, type, policy, or operation into one function taking that factor as a parameter

### [01.1]-[TOTAL_SIGNATURES]

Total functions produce one declared output for every declared input:
- Narrow partial inputs to refined value types constructed once, or widen outputs to `std::optional` or `std::expected`
- Delete unsupported overloads with `= delete("reason")` stating what callers construct instead
- Return related outcomes as one value that callers bind through `auto [mean, spread]`
- Return an empty range for no results, and `std::optional<std::vector<T>>` where absence differs from emptiness
- Declare `pre(...)`, `post(result : ...)`, and `contract_assert(...)` for programmer invariants, keeping `post`-referenced value parameters `const`

### [01.2]-[PURITY_AND_CALLABLES]

Pure functions read only arguments and compile-time constants, taking clocks, random engines, locales, and environment values from their caller. Function templates and overload sets cannot pass as values, so operations sit as `inline constexpr` function objects with `static operator()` when stateless, written data-first with pipeable partial application derived once:

```cpp
template <typename... Arms>
struct Overloaded : Arms..., std::ranges::range_adaptor_closure<Overloaded<Arms...>> {
    using Arms::operator()...;
};

template <typename... Arms>
Overloaded(Arms...) -> Overloaded<Arms...>;

template <auto Direct>
inline constexpr Overloaded dual{
    [](auto&&... args) static -> decltype(auto)
        requires std::invocable<decltype(Direct), decltype(args)...>
    { return std::invoke(Direct, std::forward<decltype(args)>(args)...); },
    [](auto&&... args) static { return Overloaded{std::bind_back<Direct>(std::forward<decltype(args)>(args)...)}; },
};

inline constexpr auto peak_amplitude = dual<[](std::ranges::input_range auto&& frames, auto project) static {
    return std::ranges::fold_left_first(frames | std::views::transform([=](const auto& frame) { return std::abs(std::invoke(project, frame)); }),
                                        std::ranges::max);
}>;
```

`peak_amplitude(frames, &Frame::gain)` and `frames | peak_amplitude(&Frame::gain)` share one body. `Overloaded` is both the arm set `visit` takes and a range adaptor closure that composes with `std::views` before any range exists.

Select callable parameter types by ownership and inlining need:

| [INDEX] | [OWNERSHIP]               | [TYPE]                                | [USE]                                                   |
| :-----: | :------------------------ | :------------------------------------ | :------------------------------------------------------ |
|  [01]   | Inline template parameter | `std::invocable<Args...> auto&&`      | Hot loops and range steps                               |
|  [02]   | Non-owning erased borrow  | `std::function_ref<R(Args...) const>` | Callbacks across translation units, bound via `std::cw` |
|  [03]   | Owned move-only callback  | `std::move_only_function<R(Args...)>` | Stored handlers capturing unique resources              |
|  [04]   | Owned copyable callback   | `std::copyable_function<R(Args...)>`  | Value-copied callbacks with `const` and `noexcept`      |

- Bind stateless functions and members without pointer storage via `std::bind_front<fn>`, `std::not_fn<pred>()`, and `std::cw<&Stage::eval>`
- Collapse `&`, `const&`, `&&`, and `const&&` accessors into one explicit-object member (`this auto&& self`) using `std::forward_like`
- Pass small trivial receivers by value (`this Vec3 self`) and write mixins with `this const auto& self` in place of CRTP
- Place `[[clang::lifetimebound]]` on explicit `this` parameters or borrowed reference parameters to reject dangling views at compile time
- Annotate functions storing a borrowed reference into an output or member with `[[clang::lifetime_capture_by(out)]]`
- Mark real-time DSP and lock-free callbacks `noexcept [[clang::nonblocking]]` or `noexcept [[clang::nonallocating]]`
- Pass mutable state in and return its successor in place of `mutable` lambdas and non-`constexpr` static locals

## [02]-[SHAPES]

Declared types hold an invariant a constructor enforces, name a case consumers visit, or own operations, and every other shape derives from its owner:
- Derive mirrors of a record (raw input, patches, columns) through `std::meta::define_aggregate`, and a variant's kind through `index()`
- Declare scalar identifiers as scoped enumerations (`enum class Mesh_id : std::uint64_t {};`) and read raw values through `std::to_underlying`
- Lift fields shared across alternatives into an enclosing product `struct` beside one `std::variant` holding per-state data
- Parameterize state machines (`Job<State = std::variant<Queued, Running, Done>>`) so transitions take a proven state (`finish(Job<Running>)`)
- Hold recursive arms in `std::indirect<Node>` and open value hierarchies in `std::polymorphic<Shader_op>` for deep copy and `const` propagation
- Define operations as hidden friends or free function objects in the owning namespace so ADL resolves them without polluting unrelated types
- Collapse classes differing by a predicate or state into one template, kinds with data into `std::variant`, kinds with rows into an annotated enum

Enforce value refinements once at construction through a reusable `Refined` template checking compile-time literals via `pre` and runtime input via `refine`:

```cpp
template <typename Value, auto Holds>
class Refined {
public:
    consteval Refined(Value raw) pre(Holds(raw))
        : value_{raw} {}

    static constexpr auto refine = std::views::filter(Holds) | std::views::transform([](auto raw) static { return Refined{std::in_place, raw}; });

    constexpr auto value(this auto&& self [[clang::lifetimebound]]) noexcept -> auto&& { return std::forward_like<decltype(self)>(self.value_); }

private:
    constexpr Refined(std::in_place_t, Value raw) noexcept
        : value_{raw} {}

    Value value_;
};

using Sample_rate = Refined<std::uint32_t, [](std::uint32_t hz) static { return hz >= 8'000U && hz <= 384'000U; }>;

inline constexpr auto over = [](auto member, auto step) static {
    return [=](auto record) {
        std::invoke(member, record) = std::invoke(step, std::invoke(member, std::move(record)));
        return record;
    };
};
```

`Sample_rate rate = 48'000U;` validates while compiling, `inputs | Sample_rate::refine` keeps each valid input, and `std::optional{raw} | Sample_rate::refine` holds at most one. `over(&Pass_node::viewport, over(&Viewport::scale, step))` returns a record with one nested field replaced, inside `std::views::transform` or alone.

### [02.1]-[VISITATION_AND_BRANCHING]

Fold closed sums through member `visit<Result>` over `Overloaded` arms that each name an alternative, so adding one fails to compile at every consumer until handled:
- Compose predicates as values (`every = [](auto... tests) static { return [=](const auto& item) { return (std::invoke(tests, item) && ...); }; }`)
- Keep each enumeration row as an annotation on its enumerator, which reflection turns into one table indexed by underlying value
- Store mappings on other static keys in `constexpr std::array<Row, N>` searched via `std::ranges::find(rows, key, &Row::key)`
- Keep conditional operators for binary value choices and replace comparison ternaries with `std::ranges::min`, `max`, and `clamp`
- Call `std::unreachable()` only where an invariant proves a path impossible; outline error formatting into `[[gnu::cold]]` functions

### [02.2]-[OWNERSHIP_AND_RESOURCES]

Every resource has one deterministic RAII owner and zero manual `new` or `delete`:

| [INDEX] | [ROLE]                          | [OWNER]                                                        |
| :-----: | :------------------------------ | :------------------------------------------------------------- |
|  [01]   | Exclusive C or OS handle        | `std::unique_ptr<T, std::constant_wrapper<release>>`           |
|  [02]   | Descriptor or other plain value | `boost::scope::unique_fd`, `make_unique_resource_checked`      |
|  [03]   | Rollback for `std::expected`    | `boost::scope::make_scope_exit`, `set_active(false)` on commit |
|  [04]   | Rollback on exception unwinding | `boost::scope::make_scope_fail`                                |
|  [05]   | C out-parameter acquisition     | `std::out_ptr(owner)` or `std::inout_ptr(owner)`               |
|  [06]   | Versioned immutable snapshot    | `immer::vector`, `immer::map`, `immer::box`, `immer::atom`     |

- Mark internal register-sized RAII handles `[[clang::trivial_abi]]` so moves and returns pass in CPU registers
- Name a release function as the deleter type, which keeps `std::unique_ptr` pointer-sized and runs on non-null handles alone
- Delete move assignment on pinned resources (`auto operator=(Pinned&&) -> Pinned& = delete;`), which suppresses every copy and move
- Pass `try_emplace` an argument with a conversion operator running the construction, so maps build expensive values on insertion alone

```cpp
using Unique_file = std::unique_ptr<std::FILE, std::constant_wrapper<std::fclose>>;

auto write_staged(std::span<const std::byte> data, const std::filesystem::path& staged, const std::filesystem::path& target)
    -> std::expected<void, std::error_code> {
    const auto proven = [](bool holds) static { return require(holds, std::error_code{errno, std::generic_category()}); };
    auto discard = boost::scope::make_scope_exit([&] { std::remove(staged.c_str()); });
    auto file = Unique_file{std::fopen(staged.c_str(), "wb")};
    return proven(file != nullptr)
        .and_then([&] { return proven(std::fwrite(data.data(), 1UZ, data.size(), file.get()) == data.size()); })
        .and_then([&] { return proven(std::fclose(file.release()) == 0); })
        .and_then([&] { return proven(std::rename(staged.c_str(), target.c_str()) == 0); })
        .transform([&] { discard.set_active(false); });
}
```

`require` lifts each C status into `std::expected` before a later call replaces `errno`, and any refusal leaves the guard active.

## [03]-[PIPELINES]

Each traversal names its intent through a range algorithm, view adaptor, `flux` combinator, or recursive fold in place of outer loop accumulators:

| [INDEX] | [TRAVERSAL_SHAPE]                   | [FORM]                                                                      |
| :-----: | :---------------------------------- | :-------------------------------------------------------------------------- |
|  [01]   | Accumulate into one value           | `std::ranges::fold_left`, `fold_left_first`, `fold_right`                   |
|  [02]   | Running prefix states or generators | `flux::ref(r).scan(f, init)`, `prescan`, `scan_first`, `flux::unfold`       |
|  [03]   | Indices, pairs, or neighbors        | `views::indices`, `enumerate`, `zip`, `zip_transform`, `pairwise_transform` |
|  [04]   | Batches, windows, strides, runs     | `flux::chunk`, `flux::slide`, `views::stride`, `views::chunk_by`, `concat`  |
|  [05]   | Early exit or search                | `views::take_while`, `ranges::find_if`, `ranges::find_last_if`, `contains`  |
|  [06]   | Filter after a costly map           | `views::cache_latest` ahead of `views::filter`                              |
|  [07]   | Collect into container              | `std::ranges::to<std::vector>()` or `append_range`                          |

- Pass range views by value or forwarding reference (`auto&&`), as `filter`, `drop_while`, and `chunk_by` cache `begin()` and refuse `const` iteration
- Project prvalue views with a by-value lambda (`[](const auto& item) { return item.cost; }`) in place of `&Item::cost`, which dangles
- Finish `flux` pipelines in an internal fold (`fold`, `sum`, `for_each`), which runs each `map` once, as `to` over a multipass pipeline repeats it
- Fold trees through recursive explicit-object lambdas (`this const auto& self`), and reach fixed points by searching `flux::unfold`

```cpp
struct Leaf_segment {
    double duration_ms{};
    double weight{};
};

struct Parallel_group;
using Stage_node = std::variant<Leaf_segment, std::indirect<Parallel_group>>;

struct Parallel_group {
    double overhead_ms{};
    std::vector<Stage_node> branches{};
};

inline constexpr auto critical_path_ms = [](this const auto& self, const Stage_node& node) -> double {
    return node.visit<double>(Overloaded{
        [](const Leaf_segment& leaf) static noexcept { return leaf.duration_ms * leaf.weight; },
        [&self](const std::indirect<Parallel_group>& group) {
            return group->overhead_ms + std::ranges::fold_left(group->branches | std::views::transform(self), 0.0, std::ranges::max);
        },
    });
};

inline constexpr auto converge = [](auto step, auto done, auto seed) static {
    auto states = flux::unfold(step, std::move(seed));
    return states[states.find_if(done)];
};

auto running_energy(std::span<const float> signal) -> std::vector<float> {
    return flux::ref(signal)
        .filter([](float sample) static { return std::isfinite(sample); })
        .map([](float sample) static { return sample * sample; })
        .scan(std::plus{}, 0.0F)
        .to<std::vector>();
}
```

## [04]-[OUTCOMES]

Every fallible operation returns its outcome as a value, selecting one type per failure kind:

| [INDEX] | [TYPE]                               | [CONCERN]                                    |
| :-----: | :----------------------------------- | :------------------------------------------- |
|  [01]   | `std::optional<T>`                   | Value absence holding no refusal reason      |
|  [02]   | `std::optional<T&>`                  | Borrowed lookup, empty when no entry matches |
|  [03]   | `std::expected<T, Error>`            | Expected failure stopping at first refusal   |
|  [04]   | `std::expected<T, immer::vector<E>>` | Independent validation joining every refusal |
|  [05]   | `pre` / `post` / `contract_assert`   | Programmer defect violating an API invariant |

- Model refusals as scoped enumerations or a `std::variant` of typed refusal records; format human text once at reporting boundaries
- Chain boolean preconditions via `require(a, e1).and_then([&] { return require(b, e2); })` in place of nested early returns
- Read elements and outcomes via `.find`, bounds-proven `operator[]`, and monadic steps in place of throwing `.at()`, `.value()`, and `std::stoi`
- Isolate foreign exceptions in one generic `catching(work, map)` boundary combinator, inspecting caught types via `std::exception_ptr_cast<E>`

```cpp
template <typename Error>
constexpr auto require(bool holds, Error error) -> std::expected<void, Error> {
    return holds ? std::expected<void, Error>{} : std::unexpected{std::move(error)};
}

template <typename Decode,
          std::ranges::input_range Range,
          typename Outcome = std::remove_cvref_t<std::invoke_result_t<Decode&, std::ranges::range_reference_t<Range>>>>
constexpr auto traverse(Range&& range, Decode decode) {
    using Held = std::expected<immer::vector<typename Outcome::value_type>, typename Outcome::error_type>;
    return std::ranges::fold_left(std::forward<Range>(range), Held{}, [&](Held held, auto&& element) {
        return std::move(held).and_then([&](auto values) {
            return std::invoke(decode, std::forward<decltype(element)>(element)).transform([&](auto value) {
                return std::move(values).push_back(std::move(value));
            });
        });
    });
}

template <typename Build, typename Error, typename... Values>
constexpr auto validate(Build build, std::expected<Values, Error>... parts) {
    const auto errors = (parts.transform([](const auto&) static {})
                             .transform_error([](Error error) static { return immer::flex_vector<Error>{std::move(error)}; })
                             .error_or({})
                         + ...);
    return require(errors.empty(), errors).transform([&] { return std::invoke(build, *std::move(parts)...); });
}

template <typename Work, typename Map, typename Error = std::invoke_result_t<Map&, std::exception_ptr>>
constexpr auto catching(Work work, Map map) noexcept -> decltype(std::expected<void, Error>{}.transform(work)) try {
    return std::expected<void, Error>{}.transform(std::move(work));
} catch (...) {
    return std::unexpected{std::invoke(map, std::current_exception())};
}
```

`traverse` decodes nothing past the first refusal, appends to an rvalue `immer::vector` in place, and reduces to `sequence` under `std::identity{}`. `validate` joins every refusal of independent parts, and `catching` lifts throwing `void` or valued work through one function-try-block.
