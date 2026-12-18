---
name: coding
description: "Use when writing or reviewing C++, covering algebraic types, function objects, range pipelines, std::expected outcomes, and boundary design"
---

# [CPP_CODING]

Keep domain logic pure. Express state transitions as values and perform effects at the boundary.

[REFERENCES]:
- [01]-[CONCURRENCY](references/concurrency.md): Senders, cooperative cancellation, atomic ordering, and snapshot publication
- [02]-[METAPROGRAMMING](references/metaprogramming.md): Concepts, structured binding packs, static reflection, and enumeration derivation
- [03]-[BOUNDARIES](references/boundaries.md): Text codecs, compile-time pattern matching, formatting, and checkpoints
- [04]-[NUMERICS](references/numerics.md): Checked and saturating math, bit operations, floating-point contracts, and unit types

Use `cpp:memory` for storage layout and `cpp:interoperability` for foreign APIs.

## [01]-[FUNCTIONS]

Signatures state accepted inputs and possible outcomes:
- Take the subject first, then only arguments the subject cannot supply
- Take compile-time modes as overloads on `std::constant_wrapper<Mode::exact>`, which callers select through `std::cw<Mode::exact>`
- Constrain `bool` overloads with `template <std::same_as<bool> Flag>` so string literals never convert to `bool`
- Mark functions `constexpr` when callers can evaluate them at compile time and `consteval` when they must
- Declare `noexcept` when all paths uphold the exception guarantee, including failure handling
- Use `_` for ignored bindings where name-independent declarations are supported
- Collapse members differing in a constant, type, policy, or operation into one function taking that factor as a parameter

### [01.1]-[TOTAL_SIGNATURES]

Total functions produce one declared output for every declared input:
- Narrow partial inputs to refined value types constructed once, or widen outputs to `std::optional` or `std::expected`
- Delete unsupported overloads with `= delete("reason")` stating what callers construct instead
- Return related outcomes as one value that callers bind through `auto [mean, spread]`
- Return an empty range for no results, and `std::optional<std::vector<T>>` where absence differs from emptiness

### [01.2]-[PURITY_AND_CALLABLES]

Pure functions take time, random state, locale, and configuration as inputs. Return the next state with the result when a step advances state. Use an `inline constexpr` function object when an overloaded or templated operation must pass as a value, with `static operator()` for a stateless call. Give a custom range closure a `std::ranges::range_adaptor_closure` base and bind its configuration from the same operation callers invoke directly.

Select callable parameter types by ownership and inlining need:

| [INDEX] | [OWNERSHIP]               | [TYPE]                                | [USE]                                              |
| :-----: | :------------------------ | :------------------------------------ | :------------------------------------------------- |
|  [01]   | Inline template parameter | `std::invocable<Args...> auto`        | Generic range steps and immediate calls            |
|  [02]   | Non-owning erased borrow  | `std::function_ref<R(Args...) const>` | Immediate calls through a fixed signature          |
|  [03]   | Owned move-only callback  | `std::move_only_function<R(Args...)>` | Stored handlers capturing unique resources         |
|  [04]   | Owned copyable callback   | `std::copyable_function<R(Args...)>`  | Value-copied callbacks with `const` and `noexcept` |

- Bind compile-time callables with `std::bind_front<fn>`, `std::bind_back<fn>`, or `std::not_fn<pred>()` without storing a function pointer
- Bind a compile-time callable to `std::function_ref` with `std::cw<fn>`
- Constrain the callable category the body invokes, such as `std::invocable<F&, Args...>` when it calls a named `F` as an lvalue
- Collapse `&`, `const&`, `&&`, and `const&&` accessors into one explicit-object member (`this auto&& self`) using `std::forward_like`
- Pass small trivial receivers by value (`this Vec3 self`) and write mixins with `this const auto& self` in place of CRTP
- Place `[[clang::lifetimebound]]` on explicit `this` or reference parameters so Clang's lifetime diagnostics can report dangling views
- Mark a parameter borrowed by `out` with `[[clang::lifetime_capture_by(out)]]` or by `this` with `[[clang::lifetime_capture_by_this]]`
- Enable `-Wfunction-effects` for callbacks `noexcept [[clang::nonblocking]]` or `noexcept [[clang::nonallocating]]`

## [02]-[SHAPES]

Declare product types for named fields and sum types for alternatives:
- Declare scalar identifiers as scoped enumerations (`enum class Mesh_id : std::uint64_t {};`) and read raw values through `std::to_underlying`
- Lift fields shared across alternatives into an enclosing product `struct` beside one `std::variant` holding per-state data
- Parameterize state machines when callers know a state statically (`finish(Job<Running>)`) and visit a variant when they discover it at run time
- Hold recursive arms in `std::indirect<Node>` and open value hierarchies in `std::polymorphic<Shader_op>` for deep copy and `const` propagation
- Define symmetric operators as hidden friends when argument-dependent lookup determines their scope

Enforce a refinement at construction. A checked factory preserves failure as a value, and an immediate constructor can reject an invalid constant with the same predicate:

```cpp
class Sample_rate {
public:
    explicit consteval Sample_rate(std::integral auto hz)
        : hz_{(valid(hz) ? static_cast<std::uint32_t>(hz) : (std::abort(), 0U))} {}

    static constexpr auto decode(std::integral auto hz) -> std::optional<Sample_rate> {
        return valid(hz) ? std::optional{Sample_rate{std::in_place, static_cast<std::uint32_t>(hz)}} : std::nullopt;
    }

    constexpr auto hertz() const -> std::uint32_t { return hz_; }

private:
    static constexpr auto valid(std::integral auto hz) -> bool { return hz >= 8'000 && hz <= 384'000; }

    constexpr Sample_rate(std::in_place_t, std::uint32_t hz)
        : hz_{hz} {}

    std::uint32_t hz_;
};
```

`Sample_rate{48'000}` validates at compile time. Both construction paths test the original integer before narrowing it.

### [02.1]-[VISITATION_AND_BRANCHING]

Fold closed sums through `visit` with one callable per case. Constrain arms to exact alternative types where implicit conversions could hide a missing case:

```cpp
template <typename... Arms>
struct Overloaded : Arms... {
    using Arms::operator()...;
};
```

- Compose predicates as values (`every = [](auto... tests) static { return [=](const auto& item) { return (std::invoke(tests, item) && ...); }; }`)
- Store mappings on other static keys in `constexpr std::array<Row, N>` searched via `std::ranges::find(rows, key, &Row::key)`
- Keep conditional operators for binary value choices. Use `std::ranges::min`, `max`, or `clamp` when the choice is an extremum or a bound
- Compute an expensive default through `or_else` or the conditional arm that reads it, as `value_or` evaluates its argument eagerly
- Pass constructor arguments to `try_emplace`. A hit skips mapped value construction but still evaluates every argument
- Reserve `std::unreachable()` for paths proven impossible and use a checked failure for invalid input

### [02.2]-[OWNERSHIP_AND_RESOURCES]

Choose an RAII owner for each resource and keep cleanup in its destructor:

| [INDEX] | [ROLE]                          | [OWNER]                                                        |
| :-----: | :------------------------------ | :------------------------------------------------------------- |
|  [01]   | Exclusive C or OS handle        | `std::unique_ptr<T, std::constant_wrapper<release>>`           |
|  [02]   | Descriptor or other plain value | `boost::scope::unique_fd`, `make_unique_resource_checked`      |
|  [03]   | Rollback for `std::expected`    | `boost::scope::make_scope_exit`, `set_active(false)` on commit |
|  [04]   | Rollback on exception unwinding | `boost::scope::make_scope_fail`                                |
|  [05]   | C out-parameter acquisition     | `std::out_ptr(owner)`                                          |
|  [06]   | C in-out handle replacement     | `std::inout_ptr(owner)` when the callee manages the old handle |

- Keep owning handles stable by deleting copy and move operations when external state refers to their address
- Use stateless pointer deleters so implementations can compress them. `std::unique_ptr` invokes its deleter only for non-null handles

```cpp
auto write_staged(std::span<const std::byte> data, const std::filesystem::path& staged, const std::filesystem::path& target)
    -> std::expected<void, std::error_code> {
    const auto proven = [](bool holds) static { return require(holds, std::error_code{errno, std::generic_category()}); };
    auto file = std::unique_ptr<std::FILE, std::constant_wrapper<std::fclose>>{std::fopen(staged.c_str(), "wbx")};
    const auto opened = proven(file != nullptr);
    auto discard = boost::scope::make_scope_exit([&] noexcept { std::remove(staged.c_str()); }, opened.has_value());
    return opened
        .and_then([&] { return proven(data.empty() || std::fwrite(data.data(), 1UZ, data.size(), file.get()) == data.size()); })
        .and_then([&] { return proven(std::fclose(file.release()) == 0); })
        .and_then([&] { return proven(std::rename(staged.c_str(), target.c_str()) == 0); })
        .transform([&] { discard.set_active(false); });
}
```

Use `write_staged` with a private staging path on the target filesystem. Exclusive creation keeps rollback from removing a preexisting file. Capture `errno` immediately after each failed POSIX call. Rename publishes the staged contents atomically. Crash durability additionally requires syncing the data and affected directories.

## [03]-[PIPELINES]

| [INDEX] | [TRAVERSAL_SHAPE]                   | [FORM]                                                                      |
| :-----: | :---------------------------------- | :-------------------------------------------------------------------------- |
|  [01]   | Accumulate into one value           | `std::ranges::fold_left`, `fold_left_first`, `fold_right`                   |
|  [02]   | Running prefix states or generators | `flux::ref(r).scan(f, init)`, `prescan`, `scan_first`, `flux::unfold`       |
|  [03]   | Indices, pairs, or neighbors        | `views::indices`, `enumerate`, `zip`, `zip_transform`, `pairwise_transform` |
|  [04]   | Batches, windows, strides, runs     | `views::stride`, `chunk_by`, `concat`, and `chunk`, `slide` or Flux's       |
|  [05]   | Early exit or search                | `views::take_while`, `ranges::find_if`, `ranges::find_last_if`, `contains`  |
|  [06]   | Filter after a costly map           | `views::cache_latest` ahead of `views::filter`, else the map collected      |
|  [07]   | Collect into container              | `std::ranges::to<std::vector>()`                                            |

- Each adaptor exists where `<version>` defines its `__cpp_lib_ranges_<name>` macro (`__cpp_lib_ranges_chunk`, `__cpp_lib_ranges_cache_latest`)
- Flux 0.4.0 provides `chunk`, `slide` and `cartesian_product`. Its `filter_map` can repeat a costly map when a cursor reads an accepted item
- Pass views by value or forwarding reference when the view lacks `const` iteration
- Return a member by value when a transform projects it from a prvalue element. Returning a reference leaves it dangling
- With `__cpp_lib_optional_range_support`, join a transform's `optional` prvalues to evaluate it once per input in one pass
- Keep borrowed sources and captures alive through traversal. A second pass needs a forward range and can repeat projections
- `views::cache_latest` is single-pass. Increment destroys cached prvalues, so take ownership of results needed later
- Finish Flux pipelines with a fold or `for_each` when materialization would repeat a costly map on a multipass sequence
- Fold trees through recursive explicit-object lambdas (`this const auto& self`), and search bounded prefixes of `flux::unfold` for fixed points

```cpp
struct Stage {
    struct Segment {
        double duration_ms;
    };

    struct Parallel {
        double overhead_ms;
        std::vector<Stage> branches;
    };

    std::variant<Segment, Parallel> work;
};

inline constexpr auto critical_path_ms = [](this const auto& self, const Stage& stage) -> double {
    return stage.work.visit<double>(Overloaded{
        [](const Stage::Segment& segment) static { return segment.duration_ms; },
        [&self](const Stage::Parallel& group) { return group.overhead_ms + std::ranges::fold_left(group.branches | std::views::transform(self), 0.0, std::ranges::max); }
    });
};

inline constexpr auto converge = [](auto step, auto done, auto seed, std::uint32_t limit) static {
    auto states = flux::unfold(step, std::move(seed)).take(limit);
    const auto found = states.find_if(done);
    return states.is_last(found) ? std::nullopt : std::optional{states[found]};
};

auto running_energy(std::span<const float> signal) -> std::vector<double> {
    return flux::ref(signal)
        .map([](double sample) static { return sample * sample; })
        .scan(std::plus{}, 0.0)
        .to<std::vector>();
}
```

`converge` counts its seed toward the search limit. `running_energy` preserves one prefix per sample, so a non-finite input remains visible in the accumulation.

## [04]-[OUTCOMES]

Every fallible operation returns its outcome as a value, selecting one type per failure kind:

| [INDEX] | [TYPE]                                    | [CONCERN]                                    |
| :-----: | :---------------------------------------- | :------------------------------------------- |
|  [01]   | `std::optional<T>`                        | Value absence holding no refusal reason      |
|  [02]   | `std::optional<T&>`                       | Borrowed lookup, empty when no entry matches |
|  [03]   | `std::expected<T, Error>`                 | Expected failure with one refusal            |
|  [04]   | `std::expected<T, immer::flex_vector<E>>` | Independent validation joining every refusal |
|  [05]   | `pre` / `post` / `contract_assert`        | Programmer invariant under a contract policy |

- Model refusals as scoped enumerations or a `std::variant` of typed refusal records; format human text once at reporting boundaries
- Use `and_then` for a fallible step, `transform` for its successful value, and `or_else` when recovery returns another outcome
- Borrow with `std::optional<T&>` or `std::expected<std::reference_wrapper<T>, Error>` for diagnostics. Bound each by its source lifetime
- Map foreign exceptions at the boundary. Inspect `std::exception_ptr_cast<E>` while an owning `exception_ptr` remains alive
- Use `pre`, `post`, and `contract_assert` for invariants. Validate external data explicitly. Mark value parameters read by `post` as `const`

```cpp
template <typename Error>
constexpr auto require(bool holds, Error error) -> std::expected<void, Error> {
    return holds ? std::expected<void, Error>{} : std::unexpected{std::move(error)};
}

template <typename Decode, std::ranges::input_range Range,
          typename Outcome = std::remove_cvref_t<std::invoke_result_t<Decode&, std::ranges::range_reference_t<Range>>>>
    requires std::ranges::sized_range<Range>
auto traverse(Range&& range, Decode decode) {
    const auto empty = std::expected<immer::vector<typename Outcome::value_type>, typename Outcome::error_type>{};
    return std::ranges::fold_left(std::forward<Range>(range), empty, [&](auto held, auto&& element) {
        return std::move(held).and_then([&](auto values) {
            return std::invoke(decode, std::forward<decltype(element)>(element)).transform([&](auto value) {
                return std::move(values).push_back(std::move(value));
            });
        });
    });
}

template <typename Build, typename Error, typename... Values>
    requires(!std::is_void_v<Values> && ...)
auto validate(Build build, std::expected<Values, Error>... parts) {
    const auto refusals = [](auto& part) {
        return part ? immer::flex_vector<Error>{} : immer::flex_vector<Error>{}.push_back(std::move(part).error());
    };
    auto errors = (immer::flex_vector<Error>{} + ... + refusals(parts));
    const bool valid = errors.empty();
    return require(valid, std::move(errors)).transform([&] { return std::invoke(build, *std::move(parts)...); });
}

template <typename Map, typename Work, typename Error = std::invoke_result_t<Map&, std::exception_ptr>>
constexpr auto contain(Map map, Work work) -> decltype(std::expected<void, Error>{}.transform(std::move(work))) try {
    return std::expected<void, Error>{}.transform([&work] { return std::invoke(std::move(work)); });
} catch (...) {
    return std::unexpected{std::invoke(map, std::current_exception())};
}
```

`traverse` stops decoding on failure and still advances the input to its end. Use an early-exit algorithm for an unbounded sequence or when advancing the source has effects. Moving the accumulated vector allows reuse of unshared nodes. `validate` joins independent refusals in parameter order and constructs the result only after every check succeeds. `contain` lifts `void` and valued work alike. Exceptions from its mapper propagate.
