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

Signatures declare trailing return types (`auto name(params) -> Type`), stating every accepted input in parameters and every outcome in return types:
- Order parameters from dependencies and policies, to an options aggregate, to runtime subjects
- Group positional options and boolean flags into one named aggregate (`sample(signal, {.cutoff_hz = 800.0, .order = 4})`)
- Pass compile-time behavior choices as `std::cw<Mode::exact>` and branch through `if constexpr (mode == Mode::exact)`
- Constrain `bool` overloads with `template <std::same_as<bool> Flag>` so string literals never convert to `bool`
- Mark pure functions `constexpr`, compile-time constructors and tables `consteval`, and non-failing boundaries `noexcept`
- Leave unused parameters unnamed and bind ignored structured-binding elements to `_`
- Collapse members differing in a constant, type, policy, or operation into one function taking that factor as a parameter
- Declare named aggregates in place of `std::pair` and `std::tuple` in parameters, returns, and fields
- Apply `std::remove_cvref_t<T>` on forwarding references alone, never on plain value or const-reference parameters
- Apply semantic attributes (`lifetimebound`, `lifetime_capture_by`, `nonblocking`, `nonallocating`, `flag_enum`, `trivial_abi`, `musttail`, `cold`)

### [01.1]-[TOTAL_SIGNATURES]

Total functions produce one declared output for every declared input, with no undocumented sentinel, null pointer, or hidden throw:
- Narrow partial inputs to refined value types constructed once, or widen outputs to `std::optional` or `std::expected`
- Delete unsupported overloads with `= delete("reason")` stating what callers construct instead
- Return `std::optional<const Entry&>` from lookups in place of nullable pointers or end iterators
- Return named product aggregates by value in place of out-parameters, relying on guaranteed copy elision and NRVO
- Treat empty ranges as valid results; reserve `std::optional<std::vector<T>>` for domains separating absence from emptiness
- Declare `pre(...)`, `post(result : ...)`, and `contract_assert(...)` for programmer invariants, keeping `post`-referenced value parameters `const`

### [01.2]-[PURITY_AND_CALLABLES]

Pure functions read only arguments and compile-time constants, taking clocks, random engines, locales, and environment values from their caller. Function templates and overload sets cannot pass as values, so operations sit as `inline constexpr` function objects with `static operator()` when stateless, written data-first with pipeable partial application derived once:

```cpp
template <typename Step>
struct Pipe : std::ranges::range_adaptor_closure<Pipe<Step>> {
    Step step;

    constexpr auto operator()(this auto&& self, auto&& data) -> decltype(auto) {
        return std::invoke(std::forward_like<decltype(self)>(self.step), std::forward<decltype(data)>(data));
    }
};

template <auto Direct>
inline constexpr auto dual = [](auto&&... args) static -> decltype(auto) {
    if constexpr (std::invocable<decltype(Direct), decltype(args)...>) {
        return std::invoke(Direct, std::forward<decltype(args)>(args)...);
    } else {
        return Pipe{{}, std::bind_back<Direct>(std::forward<decltype(args)>(args)...)};
    }
};

inline constexpr auto peak_amplitude = dual<[](std::ranges::input_range auto&& frames, auto project) static {
    return std::ranges::fold_left_first(
        std::forward<decltype(frames)>(frames)
            | std::views::transform([project](const auto& frame) { return std::abs(std::invoke(project, frame)); }),
        std::ranges::max);
}>;
```

`peak_amplitude(frames, &Frame::gain)` and `frames | peak_amplitude(&Frame::gain)` share one body, and `Pipe` composes with `std::views` before any range exists.

Select callable parameter types by ownership and inlining need:

| [INDEX] | [OWNERSHIP]               | [TYPE]                                | [USE]                                                   |
| :-----: | :------------------------ | :------------------------------------ | :------------------------------------------------------ |
|  [01]   | Inline template parameter | `std::invocable<Args...> auto&&`      | Zero-overhead hot loops and range steps                 |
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

```cpp
template <typename Element>
class Ring_window {
public:
    constexpr auto operator[](this auto&& self [[clang::lifetimebound]], std::size_t index) -> auto&& {
        return std::forward_like<decltype(self)>(self.samples_[index]);
    }

    auto view(this const Ring_window& self [[clang::lifetimebound]]) noexcept -> std::span<const Element> {
        return self.samples_;
    }

private:
    std::vector<Element> samples_{};
};
```

## [02]-[SHAPES]

Each domain concept owns one type with constructible values matching valid domain states, omitting wrapper layers, loose constant groups, and speculative bases:
- Declare plain data products as `struct` aggregates with member initializers, reserving `class` for types enforcing private invariants
- Declare scalar identifiers as scoped enumerations (`enum class Mesh_id : std::uint64_t {};`) and read raw values through `std::to_underlying`
- Mark bitmask enumerations `enum class [[clang::flag_enum]] Pass_flags : std::uint32_t` with explicit power-of-2 enumerators
- Lift fields shared across alternatives into an enclosing product `struct` beside one `std::variant` holding per-state data
- Parameterize state machines (`Job<State = std::variant<Queued, Running, Done>>`) so transitions take a proven state (`finish(Job<Running>)`)
- Hold recursive arms in `std::indirect<Node>` and open value hierarchies in `std::polymorphic<Shader_op>` for deep copy and `const` propagation
- Define operations as hidden friends or free function objects in the owning namespace so ADL resolves them without polluting unrelated types
- Encode single-option behavior variations as one configuration field in place of parallel subclasses or duplicate paths

Enforce value refinements once at construction through a reusable `Refined` template checking compile-time literals via `pre` and runtime input via `of`:

```cpp
template <typename Value, auto Holds>
class Refined {
public:
    consteval Refined(Value raw) pre(Holds(raw))
        : value_{raw} {}

    static constexpr auto of(Value raw) noexcept -> std::optional<Refined> {
        return Holds(raw) ? std::optional{Refined{std::in_place, raw}} : std::nullopt;
    }

    constexpr auto value(this auto&& self [[clang::lifetimebound]]) noexcept -> auto&& {
        return std::forward_like<decltype(self)>(self.value_);
    }

private:
    constexpr Refined(std::in_place_t, Value raw) noexcept
        : value_{raw} {}

    Value value_;
};

using Sample_rate = Refined<std::uint32_t, [](std::uint32_t hz) static { return hz >= 8'000u && hz <= 384'000u; }>;

inline constexpr auto over = [](auto member, auto step) static {
    return [=](auto record) {
        auto& slot = std::invoke(member, record);
        slot = std::invoke(step, std::move(slot));
        return record;
    };
};
```

`Sample_rate rate = 48'000u;` validates while compiling, `Sample_rate::of(input)` validates runtime input once, and `over(&Pass_node::viewport, over(&Viewport::scale, step))` updates a nested field on a value copy inside `std::views::transform`.

### [02.1]-[VISITATION_AND_BRANCHING]

Fold closed sums through member `variant::visit` over an `Overloaded` aggregate with no generic `auto` arm, so adding an alternative fails to compile at every consumer until handled:

```cpp
template <typename... Arms>
struct Overloaded : Arms... {
    using Arms::operator()...;
};

struct Mesh_draw {
    std::uint32_t mesh_index{};
    std::uint32_t instance_count{};
};

struct Dispatch_compute {
    std::uint32_t group_x{};
    std::uint32_t group_y{};
};

struct Blit_region {
    std::uint32_t width{};
    std::uint32_t height{};
};

using Render_command = std::variant<Mesh_draw, Dispatch_compute, Blit_region>;

inline constexpr auto command_work_units = [](const Render_command& command) static noexcept -> std::uint64_t {
    return command.visit<std::uint64_t>(Overloaded{
        [](const Mesh_draw& draw) static noexcept { return static_cast<std::uint64_t>(draw.instance_count); },
        [](const Dispatch_compute& compute) static noexcept { return static_cast<std::uint64_t>(compute.group_x) * compute.group_y; },
        [](const Blit_region& blit) static noexcept { return static_cast<std::uint64_t>(blit.width) * blit.height; },
    });
};
```

- Compose predicates as values (`every = [](auto... tests) static { return [=](const auto& item) { return (std::invoke(tests, item) && ...); }; }`)
- Store static keyed mappings in `constexpr std::array<Row, N>` searched via `std::ranges::find(rows, key, &Row::key)`
- Keep conditional operators for binary value choices and replace comparison ternaries with `std::ranges::min`, `max`, and `clamp`
- Call `std::unreachable()` only where an invariant proves a path impossible; outline error formatting into `[[gnu::cold]]` functions

### [02.2]-[OWNERSHIP_AND_RESOURCES]

Every resource has one deterministic RAII owner and zero manual `new` or `delete`:

| [INDEX] | [ROLE]                          | [OWNER]                                                    |
| :-----: | :------------------------------ | :--------------------------------------------------------- |
|  [01]   | Exclusive C or OS handle        | `std::unique_ptr<T, Stateless_deleter>`                    |
|  [02]   | Non-pointer OS descriptor       | `boost::scope::make_unique_resource_checked`               |
|  [03]   | Rollback for `std::expected`    | `boost::scope::make_scope_exit` dismissed on commit        |
|  [04]   | Rollback on exception unwinding | `boost::scope::make_scope_fail`                            |
|  [05]   | C out-parameter acquisition     | `std::out_ptr(owner)` or `std::inout_ptr(owner)`           |
|  [06]   | Versioned immutable snapshot    | `immer::vector`, `immer::map`, `immer::box`, `immer::atom` |

- Mark internal register-sized RAII handles `[[clang::trivial_abi]]` so moves and returns pass in CPU registers
- Keep custom deleters stateless so `std::unique_ptr` stays pointer-sized, omitting redundant null checks inside the deleter
- Inherit one `Non_copyable` base deleting copy to suppress copy and move on pinned resources without repeating special members
- Return owned locals directly without `std::move` to preserve NRVO, and construct expensive map entries lazily via `try_emplace(key, Lazy{make})`
- Use `make_scope_exit` with `set_active(false)` on commit for `std::expected` rollbacks, as `make_scope_fail` triggers on exception unwinding alone

```cpp
struct File_closer {
    static auto operator()(std::FILE* handle) noexcept -> void { std::fclose(handle); }
};

using Unique_file = std::unique_ptr<std::FILE, File_closer>;

auto write_staged(std::span<const std::byte> data, const std::filesystem::path& temp_path,
                  const std::filesystem::path& final_path) noexcept -> std::expected<void, std::error_code> {
    const auto last_errno = []() static noexcept { return std::error_code{errno, std::generic_category()}; };
    auto cleanup = boost::scope::make_scope_exit([&]() noexcept {
        std::error_code ignored;
        std::filesystem::remove(temp_path, ignored);
    });
    const auto open_temp = [&]() noexcept -> std::expected<Unique_file, std::error_code> {
        auto handle = Unique_file{std::fopen(temp_path.c_str(), "wb")};
        return handle ? std::expected<Unique_file, std::error_code>{std::move(handle)} : std::unexpected{last_errno()};
    };
    const auto flush_data = [&](Unique_file handle) noexcept -> std::expected<void, std::error_code> {
        const auto written = std::fwrite(data.data(), 1u, data.size(), handle.get());
        return (written == data.size() && std::fclose(handle.release()) == 0)
                   ? std::expected<void, std::error_code>{}
                   : std::unexpected{last_errno()};
    };
    const auto publish = [&]() noexcept -> std::expected<void, std::error_code> {
        std::error_code rename_error;
        std::filesystem::rename(temp_path, final_path, rename_error);
        return rename_error ? std::expected<void, std::error_code>{std::unexpected{rename_error}} : std::expected<void, std::error_code>{};
    };
    return open_temp().and_then(flush_data).and_then(publish).transform([&]() noexcept { cleanup.set_active(false); });
}
```

## [03]-[PIPELINES]

Each traversal names its intent through a range algorithm, view adaptor, `flux` combinator, or recursive fold in place of outer loop accumulators:

| [INDEX] | [TRAVERSAL_SHAPE]                   | [FORM]                                                                      |
| :-----: | :---------------------------------- | :-------------------------------------------------------------------------- |
|  [01]   | Accumulate into one value           | `std::ranges::fold_left`, `fold_left_first`, `fold_right`                   |
|  [02]   | Running prefix states or generators | `flux::ref(r).scan(f, init)`, `prescan`, `scan_first`, `flux::unfold`       |
|  [03]   | Indices, pairs, or neighbors        | `views::indices`, `enumerate`, `zip`, `zip_transform`, `pairwise_transform` |
|  [04]   | Batches, windows, strides, runs     | `flux::chunk`, `flux::slide`, `views::stride`, `views::chunk_by`, `concat`  |
|  [05]   | Early exit or search                | `views::take_while`, `ranges::find_if`, `ranges::find_last_if`, `contains`  |
|  [06]   | Single-pass map and filter          | `flux::ref(r).filter_map(step)` or `flux::cache_last`                       |
|  [07]   | Collect into container              | `std::ranges::to<std::vector>()` or `append_range`                          |

- Pass range views by value or forwarding reference (`auto&&`), never `const&`, as `filter`, `drop_while`, and `chunk_by` cache `begin()`
- Project prvalue views with a by-value lambda (`[](const auto& item) { return item.cost; }`) in place of `&Item::cost`, which dangles
- Use `flux` internal iteration (`for_each_while`, `filter_map`, `scan`) for bounds-checked single-pass pipelines without double evaluation
- Use recursive explicit-object lambdas (`this const auto& self`) for tree folds and `[[clang::musttail]]` on trivially destructible fixed points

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

inline constexpr auto converge =
    []<typename Step, typename Done, typename State>(this const auto& self, Step step, Done done, State state) -> State
    requires(std::is_trivially_destructible_v<Step> && std::is_trivially_destructible_v<Done>
             && std::is_trivially_destructible_v<State>)
{
    auto next = std::invoke(step, state);
    if (std::invoke(done, state, next)) {
        return next;
    }
    [[clang::musttail]] return self(step, done, next);
};

auto running_energy(std::span<const float> signal) -> std::vector<float> {
    return flux::ref(signal)
        .filter_map([](float sample) static noexcept { return std::isfinite(sample) ? std::optional{sample * sample} : std::nullopt; })
        .scan(std::plus{}, 0.0f)
        .to<std::vector>();
}
```

## [04]-[OUTCOMES]

Every fallible operation returns its outcome as a value, selecting one type per failure kind:

| [INDEX] | [TYPE]                             | [CONCERN]                                    |
| :-----: | :--------------------------------- | :------------------------------------------- |
|  [01]   | `std::optional<T>`                 | Value absence holding no refusal reason      |
|  [02]   | `std::optional<T&>`                | Borrowed lookup replacing nullable pointers  |
|  [03]   | `std::expected<T, Error>`          | Expected failure stopping at first refusal   |
|  [04]   | `std::expected<T, std::vector<E>>` | Independent validation joining every refusal |
|  [05]   | `pre` / `post` / `contract_assert` | Programmer defect violating an API invariant |

- Model refusals as scoped enumerations or a `std::variant` of typed refusal records; format human text once at reporting boundaries
- Chain dependent steps through `.transform`, `.and_then`, `.transform_error`, `.or_else`, `.value_or`, and `.error_or`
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
          typename Outcome = std::remove_cvref_t<std::invoke_result_t<Decode&, std::ranges::range_reference_t<Range>>>,
          typename Values = std::vector<typename Outcome::value_type>>
constexpr auto traverse(Range&& range, Decode decode) -> std::expected<Values, typename Outcome::error_type> {
    return std::ranges::fold_left(std::forward<Range>(range), std::expected<Values, typename Outcome::error_type>{}, [&](auto held, auto&& element) {
        return std::move(held).and_then([&](Values values) {
            return std::invoke(decode, std::forward<decltype(element)>(element)).transform([&](auto value) {
                return values.push_back(std::move(value)), std::move(values);
            });
        });
    });
}

template <typename Build, typename Error, typename... Values>
    requires(sizeof...(Values) > 0)
constexpr auto validate(Build build, std::expected<Values, Error>... parts)
    -> std::expected<std::invoke_result_t<Build&, Values...>, std::vector<Error>> {
    using Result = std::expected<std::invoke_result_t<Build&, Values...>, std::vector<Error>>;
    auto errors = std::array<std::optional<Error>, sizeof...(Values)>{
                      (parts ? std::optional<Error>{} : std::optional{std::move(parts).error()})...}
                  | std::views::join | std::ranges::to<std::vector>();
    return errors.empty() ? Result{std::invoke(build, *std::move(parts)...)} : std::unexpected{std::move(errors)};
}

template <typename Work,
          typename Map,
          typename Outcome = decltype(std::expected<void, std::invoke_result_t<Map&, std::exception_ptr>>{}.transform(std::declval<Work>()))>
    requires std::is_nothrow_invocable_v<Map&, std::exception_ptr>
constexpr auto catching(Work work, Map map) noexcept -> Outcome try {
    return std::expected<void, typename Outcome::error_type>{}.transform(std::move(work));
} catch (...) {
    return std::unexpected{std::invoke(map, std::current_exception())};
}
```

`traverse` decodes nothing past first refusal and reduces to `sequence` under `std::identity{}`, `validate` collects independent refusals through optional-as-range `views::join`, and `catching` translates throwing `void` or valued work once without rethrowing.
