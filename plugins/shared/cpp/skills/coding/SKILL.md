---
name: coding
description: "Use when writing or reviewing C++ or Objective-C++, covering functional design with value types and results, ownership, compile-time evaluation, memory layout, concurrency, host builds, and C faces"
---

# [CPP_CODING]

Covers C++ and Objective-C++ design from signature shape to host and C boundaries, with the standard library as vocabulary and a package implementing its proposal for each member the library lacks.

[REFERENCES]:
- [01]-[FUNCTIONS](references/functions.md): Combinators, functions as data, specialization, adapters, and the composition root
- [02]-[EXPRESSIONS](references/expressions.md): Initialization, exhaustive switches, member `visit`, bindings, and recursion
- [03]-[TYPES](references/types.md): Constrained and tagged values, sum types, enumerations, and resource owners
- [04]-[IMMUTABLE_DATA](references/immutable-data.md): Snapshots, values and entities, `immer` structures, and their cost
- [05]-[OWNERSHIP](references/ownership.md): Borrowing members as views, optional borrows, stored borrows, captures, and caller arenas
- [06]-[RESULTS](references/results.md): Validation, workflows, accumulation, foreign failures, messages, and the entry point
- [07]-[EFFECTS](references/effects.md): Isolation, injection, `stdexec` deferral, environment, scopes, and policies
- [08]-[STATE](references/state.md): Transitions, caches, engines held by value, and loops
- [09]-[STREAMS](references/streams.md): Senders, sequences, `run_loop` agents, replies, and event sourcing
- [10]-[LANGUAGE_FEATURES](references/language-features.md): Type parameters, static requirements, free functions, construction, literals, call sites
- [11]-[ATTRIBUTES](references/attributes.md): Required, allowed, and banned attributes, each with its reason
- [12]-[COMPILE_TIME](references/compile-time.md): Checked literals, computed tables, constraints, and packs
- [13]-[SEQUENCES](references/sequences.md): Projections, reductions, view pipelines, positions, and moved elements
- [14]-[MEMORY](references/memory.md): Field layout, column storage, generation handles, caller buffers, and checked arithmetic
- [15]-[CONCURRENCY](references/concurrency.md): Parallel loops, guarded state, workers, and atomics
- [16]-[MODULES](references/modules.md): Module units, partitions, the global module fragment, and a header face
- [17]-[HOSTS](references/hosts.md): Build families, Objective-C++, the Rhino dialect, and the Unreal dialect
- [18]-[C_ABI](references/c-abi.md): Exports, layout asserts, status, callbacks, generation handles, text and spans, and threads
- [19]-[CHECKS](references/checks.md): Custom clang-tidy query checks, limits, warnings, and sanitizers

[EXAMPLES]:
- Blocks holding a `main` definition or an `extern "C"` face definition are source units, and every other block is a header
- `main` is written `auto main() -> int`, as `custom-leading-return` refuses a leading return type on it
- Findings on a block change its form, or its role through the `main` or face entry it stands for, never an exemption

## [01]-[CURRENT_FORMS]

Forms recalled from an older standard take the member that replaced them, and `Both` marks a form Apple clang 21.0.0 with libc++ 22.1.6 and LLVM 23.1.6 with its libc++ each compile:

| [INDEX] | [OLDER_FORM]                                          | [CURRENT_FORM]                                                  | [BUILDS] |
| :-----: | :---------------------------------------------------- | :-------------------------------------------------------------- | :------- |
|  [01]   | CRTP base, one overload per `const` or `&&` qualifier | `this Self&& self` parameter, `std::forward_like`               | Both     |
|  [02]   | Recursive pack template, `std::index_sequence`        | Pack indexing `Ts...[0]`, binding pack `auto [... xs]`, fold    | Both     |
|  [03]   | Tuple or brace list walked by an index sequence       | `template for` over a tuple, aggregate, or brace list           | LLVM 23  |
|  [04]   | Tag dispatch, `static_assert` over a trait in a body  | Concept, `requires`, `if constexpr (requires { ... })`          | Both     |
|  [05]   | Output parameter, `std::pair<T, bool>`, sentinel      | `std::optional`, `std::expected`, aggregate return              | Both     |
|  [06]   | Nullable `T*` parameter or return                     | `std::optional<T&>`                                             | Both     |
|  [07]   | `std::stoi`, `strtol`, `sscanf`, stream extraction    | `std::from_chars`, its `ec` parting out of range from malformed | Both     |
|  [08]   | Streams, `printf`, `std::to_string`, concatenation    | `std::format`, `std::print`, `std::format_to_n`                 | Both     |
|  [09]   | `std::map` or `std::set` read more than written       | `std::flat_map`, `std::flat_set`                                | Both     |
|  [10]   | `std::visit` with a visitor class, `std::get`         | Member `visit` over an overload set of lambdas                  | Both     |
|  [11]   | Pointer with a length, row and column arithmetic      | `std::span`, `std::mdspan` indexed `[row, column]`              | Both     |
|  [12]   | `= delete` beside a comment                           | `= delete("<reason>")`                                          | Both     |
|  [13]   | `std::bind` and its placeholders                      | `std::bind_front`, `std::bind_back`                             | Both     |
|  [14]   | Binder storing a function pointer                     | `std::bind_front<f>(args...)`                                   | LLVM 23  |
|  [15]   | Loop pushing into a container, `std::accumulate`      | `std::ranges::to`, `append_range`, `std::ranges::fold_left`     | Both     |
|  [16]   | Fold seeded by an element or run from the back        | `std::ranges::fold_left_first`, `fold_right`                    | LLVM 23  |
|  [17]   | `std::views::iota` from a zero typed as its count     | `std::views::indices(count)`                                    | Both     |
|  [18]   | Counter beside a range                                | `std::views::enumerate`                                         | LLVM 23  |
|  [19]   | Index loop over neighbors or parallel arrays          | `std::views::pairwise`, `adjacent`, `zip`, `chunk_by`           | Both     |
|  [20]   | Ranges copied into one, every nth element by index    | `std::views::concat`, `stride`                                  | LLVM 23  |

- Shared packages, which `xcode` and `llvm` both build, use `Both` rows, and an `LLVM 23` member stays in a unit `llvm` alone builds
- Units the `unreal` family builds hold C++20 members alone, the engine's standard
- Shared code tests no feature-test macro, as Xcode's libc++ leaves `__cpp_lib_ranges_fold` undefined beside its `fold_left`
- Xcode's libc++ defines `__cpp_lib_bind_front` as `202306L` and declares no `bind_front<f>` overload, and neither library declares `bind_back<f>`
- Shared code holds no non-void `std::expected` in a container or view, where Xcode's libc++ recurses in its `operator==` constraint and LLVM 23's does not (PR160431)
- Iterating a `std::optional` needs `-fexperimental-library` in both libraries, which no family passes
- Both libraries lack `function_ref`, `move_only_function`, `copyable_function`, `inplace_vector`, `generator`, `std::indirect`, and `<stacktrace>`
- Both libraries lack `submdspan`, `start_lifetime_as`, `std::atomic<std::shared_ptr>`, `<stdfloat>`, `std::simd`, and `std::execution` senders
- Both libraries lack `views::chunk`, `slide`, `cartesian_product`, and `as_const`, and neither compiler has contracts or `<meta>` reflection
- Absent members come from the package implementing their proposal (`stdexec` for `std::execution`), never a weaker stand-in or a hand copy
- `std::span` from a braced list builds under Apple's libc++ alone, and a list passes as `std::array`
- `trivially_relocatable_if_eligible` parses under Apple clang alone, as LLVM 23 lacks it, and no declaration spells it
- Rules reach C++ through compiler warnings and clang-tidy alone, as ast-grep reads no C++
- Use `references/language-features.md` for declarations replacing a family of members
- Use `references/checks.md` for the check, warning, or sanitizer enforcing each rule

## [02]-[FUNCTIONS]

Function signatures are contracts: parameter types describe every value a function accepts, and its return type every outcome its caller handles. Callables take the form their use states:

| [INDEX] | [USE]                                       | [FORM]                                                               |
| :-----: | :------------------------------------------ | :------------------------------------------------------------------- |
|  [01]   | Called before return                        | Template parameter constrained by `std::invocable`, `std::predicate` |
|  [02]   | Stored beside callables of other types      | `std::function<R(Args...)>` in one member or container               |
|  [03]   | Stored by a consumer that can be a template | Type parameter of its owner                                          |
|  [04]   | Chosen at compile time                      | Template constrained by a concept                                    |
|  [05]   | Arriving at run time                        | Interface of pure virtual members behind `std::unique_ptr`           |
|  [06]   | Leading arguments fixed                     | `std::bind_front`, lambda capturing by value                         |
|  [07]   | Crossing a C face                           | Function pointer beside a `void*` context                            |

- Members differing only in a number, flag, or applied function are one member taking it as a parameter
- Parameters order dependencies and configuration, then policy, then the value, and `std::bind_front` specializes them at a composition root
- Grouped inputs and outputs are named aggregates, and `std::pair` and `std::tuple` stay out of signatures
- Operations reading no private member are free functions in their type's namespace, found by argument-dependent lookup
- Results reach a reader, as `bugprone-unused-return-value` reports each discarded `rasm::` or outcome result, and `[[nodiscard]]` stays off
- Use `references/functions.md` for combinators, functions as data, adapters, and the composition root
- Use `references/attributes.md` for each attribute a declaration takes or omits

### [02.1]-[HONEST_SIGNATURES]

Functions honor their signature when each declared input yields a declared output, with no exception, sentinel, or output parameter as an outcome the signature omits:
- `std::uint32_t -> Extent` is dishonest where zero fails, and `std::expected<Extent, Refusal>` as its return states every outcome
- Absence is `std::optional` or `std::optional<T&>`, never `-1`, `nullptr`, `npos`, zero, or an empty string standing for it
- Values reach callers through the return, an aggregate grouping more than one, and a `T&` parameter changes a caller's object in place alone
- Effects reporting failure return `std::expected<void, E>`, and `void` stays on an effect that cannot fail
- Raw `T*` stays at a C face, and signatures elsewhere take views, borrows, or owners

### [02.2]-[PURITY]

Functions are pure when their result depends on their arguments alone and evaluation changes nothing outside them, and a pure call's result replaces the call. Side effects are writes to members, statics, or globals, writes through a reference parameter, I/O, and reads of ambient input:
- Ambient inputs (clocks, `std::getenv`, `std::random_device`, global locale, working directory) are read at a composition root and passed
- Mutation of a local that never escapes is no side effect, and a function filling the value it returns stays pure
- Function-local `static` state, `mutable` lambdas, and namespace-scope objects with dynamic initialization or exit-time destruction stay out

### [02.3]-[HIGHER_ORDER_FUNCTIONS]

Higher-order functions own stable control flow and their caller supplies the varying rule: `std::ranges::count_if` owns iteration and its predicate owns inclusion, `std::optional::or_else` owns absence and its callable owns the fallback. Call sites select the form:
- `std::bind_front` specialization where it shortens every call site
- `std::array` of function pointers where behaviors share a signature and vary as data
- `std::ranges::all_of`, `any_of`, or `none_of` where a short-circuiting boolean answers
- Ordered table of predicate and result pairs with an explicit fallback for a first-match decision over values
- Returned lambda narrowing a wide API to one operation
- Ordinary function where a helper outgrows the duplication it removes or hides ordering, effects, absence, or termination

## [03]-[EXPRESSIONS]

Expressions evaluate to values and statements perform effects: a loop whose body performs an effect per element stays a statement, and a choice between values is an expression. Values are built in one expression naming each field at creation:
- Aggregates initialize by designated initializers naming every field in declaration order (`-Wmissing-field-initializers`)
- Values computed in steps come from a lambda called in place, never a local declared and assigned later
- Locals nothing moves from are `const auto`, a type spelled where an initializer leaves its width or signedness unstated
- Choices among values are one conditional expression, chained `?:` for ordered cases, or a `switch` inside a lambda called in place
- Switches over an enumeration return from every enumerator with no `default` (`-Wswitch-enum`, `-Wcovered-switch-default`)
- `std::unreachable()` traps under debug hardening alone, so it follows such a `switch` only over values an enumerator or refusing decode made
- Variants fold through member `visit` over one arm per alternative, and `std::get` and `std::get_if` stay out
- `Overloaded`, a struct inheriting each lambda's `operator()` for member `visit`, is declared once per package, as the standard has none
- Structured bindings name fields a scope reads and `_` fields it discards, and a binding in an `if` condition tests its object
- Text differing by case is one expression choosing complete values or one `std::format` call, never fragments joined
- Use `references/expressions.md` for initialization, switches, `visit`, bindings, and recursion

### [03.1]-[RECURSION]

Recursive functions need a base case returning the final value, a recursive case moving closer to it, and a return on every path. Depth and successor sharing select the form:

| [INDEX] | [APPROACH]                          | [USE_WHEN]                            | [COST]                             |
| :-----: | :---------------------------------- | :------------------------------------ | :--------------------------------- |
|  [01]   | Direct recursion                    | Depth small and bounded by data shape | Unbounded depth grows the stack    |
|  [02]   | `[[clang::musttail]] return f(...)` | Tail call, unbounded depth            | Caller and callee signatures match |
|  [03]   | Loop over a `std::vector` stack     | Non-tail recursion, unbounded depth   | Frames become heap entries         |
|  [04]   | Fold over a sequence                | One state threaded over elements      | Intermediate states are discarded  |
|  [05]   | Walk with a visited set             | Shared or cyclic successors           | Graph built before the walk        |

- Depth and loop counts an untrusted input drives hold a bound its caller passes

## [04]-[TYPES]

Each state a consumer inspects is one alternative, and a constructor or factory is the only path to a value:

| [INDEX] | [CONCERN]                                 | [TYPE]                                                                 |
| :-----: | :---------------------------------------- | :--------------------------------------------------------------------- |
|  [01]   | Closed set of labels                      | `enum class` over the narrowest underlying type its values fit         |
|  [02]   | Closed set of cases with data             | `std::variant` of aggregates                                           |
|  [03]   | Value with an invariant                   | Class with a private constructor and an `expected` factory             |
|  [04]   | Literal with an invariant                 | `consteval` constructor                                                |
|  [05]   | Record without an invariant               | Aggregate with public fields, designated initializers                  |
|  [06]   | Quantities sharing a representation       | Tagged wrapper per meaning                                             |
|  [07]   | Duration or instant                       | `std::chrono` duration, `time_point` of `steady_clock` for an interval |
|  [08]   | Owned resource                            | Standard owner, else a move-only class releasing once                  |
|  [09]   | History or snapshot shared across threads | `immer::vector`, `immer::flex_vector`, `immer::map`                    |

- Constructed objects are usable: collaborators, limits, and policy arrive as constructor parameters, and no `init` or setter sequence follows
- Types hold members that own their resources and declare no special member, and a hand-written owner alone declares all five
- Hand-written owners empty a moved-from source through `std::exchange` and take `[[clang::trivial_abi]]` where nothing records their address
- Types other objects point into (registered, intrusive, self-referential) delete copy and move with `= delete("<reason>")`
- Members are declared in lifetime order, an owner before each member borrowing from it
- Options are one aggregate with a default member initializer per field, set by designated initializers at its call
- `struct` holds fields no rule relates, `class` holds an invariant its private fields keep
- Flags with companion fields meaningful in one state become one alternative per state
- Layout and trait facts a wire format or a host relies on are a `static_assert` beside the type
- Unscoped `enum` stays inside `extern "C"`, and type tests (`dynamic_cast`, `typeid`, `std::is_same_v` branches) become a variant arm or an overload

### [04.1]-[IMMUTABILITY]

Values are `const` once built, and a change builds a successor from an old value and the information the change needs:
- Fields stay non-`const`, as a `const` member deletes assignment, and immutability comes from `const` objects and functions returning successors
- Transitions take the old value by value and return their changed copy, so a caller done with it moves it in and pays no copy
- `const` reaches the object alone: a pointer, `std::span`, or `std::shared_ptr<T>` member leaves its target writable
- Snapshots shared across threads hold values, `std::shared_ptr<const T>`, or `immer` collections, whose updates share unchanged nodes
- Snapshots threads replace sit in an `immer::atom`, as neither library declares `std::atomic<std::shared_ptr<T>>`
- Use `references/types.md` for each form
- Use `references/immutable-data.md` for snapshots, values and entities, persistent structures, and cost

## [05]-[OWNERSHIP]

Signatures state what a function does with each argument:

| [INDEX] | [USE]                          | [PARAMETER]                                                              |
| :-----: | :----------------------------- | :----------------------------------------------------------------------- |
|  [01]   | Read                           | `const T&`, by value for a trivially copyable type of 2 pointers or less |
|  [02]   | Read a sequence, text, or grid | `std::span<const T>`, `std::string_view`, `std::mdspan`                  |
|  [03]   | Kept or consumed               | By value, moved once into place                                          |
|  [04]   | Changed in place               | `T&`                                                                     |
|  [05]   | Absent or present borrow       | `std::optional<T&>`                                                      |
|  [06]   | Forwarded by generic code      | `T&&` with `std::forward`                                                |

Stored relations take the type naming them:

| [INDEX] | [RELATION]                               | [TYPE]                                                            |
| :-----: | :--------------------------------------- | :---------------------------------------------------------------- |
|  [01]   | Sole owner                               | Value member, `std::unique_ptr` for an incomplete or virtual type |
|  [02]   | Owners with unrelated lifetimes          | `std::shared_ptr<const T>`                                        |
|  [03]   | C handle                                 | `std::unique_ptr<T, Deleter>`, filled through `std::out_ptr`      |
|  [04]   | Element of a pool reusing its slots      | Index with a generation                                           |
|  [05]   | Borrow in a class deleting copy and move | `T&` member                                                       |
|  [06]   | Borrow in a copyable holder              | `std::reference_wrapper<T>`, `std::span`, `std::string_view`      |
|  [07]   | Borrow a holder's move detaches          | `std::optional<T&>`, emptied by the move                          |

- Members lending part of their object return a view (`std::span`, `std::string_view`, `std::mdspan`, `std::optional<T&>`)
- Lending members mark their object parameter `[[clang::lifetimebound]]`, one explicit object parameter serving `const` and mutable objects
- Parameters a call stores into another parameter take `[[clang::lifetime_capture_by(<parameter>)]]`
- Element references, iterators, and views end at their container's next insertion, erase, or move, and an index or key survives it
- Lambdas stored, posted, or returned capture by value or by move in an init-capture, `[&]` staying for a lambda called before its scope ends
- Callbacks an object registers with a longer-lived source are removed by a handle it holds as a member
- Coroutines take parameters by value and coroutine lambdas capture nothing, as a borrow or capture can end before the frame resumes
- No lock, reference into a container, or iterator is held across a suspension point
- Callees reading a shared object take `const T&`, as a `std::shared_ptr` copy is an atomic increment per call
- Objects a host adopts leave through `std::unique_ptr::release` at the call handing them over, and `new` appears nowhere else
- Use `references/ownership.md` for borrowing members, optional borrows, stored borrows, captures, and arenas

## [06]-[RESULTS]

Every fallible function returns an outcome type, and one type serves one concern:

| [INDEX] | [TYPE]                             | [CONCERN]                                        |
| :-----: | :--------------------------------- | :----------------------------------------------- |
|  [01]   | `std::optional<T>`                 | Absence without a reason                         |
|  [02]   | `std::optional<T&>`                | Borrow a lookup can miss                         |
|  [03]   | `std::expected<T, E>`              | One failure a caller branches on                 |
|  [04]   | `std::expected<void, E>`           | Effect that reports failure and returns no value |
|  [05]   | `std::expected<T, std::vector<E>>` | Every failure of independent checks              |

### [06.1]-[COMPOSITION]

Dependent steps bind and stop at their first failure, and independent checks all run and return every failure:

| [INDEX] | [STEP]                        | [MEMBER]               |
| :-----: | :---------------------------- | :--------------------- |
|  [01]   | `T -> U`                      | `transform`            |
|  [02]   | `T -> expected<U, E>`         | `and_then`             |
|  [03]   | `E -> F`                      | `transform_error`      |
|  [04]   | `E -> expected<T, F>`         | `or_else`              |
|  [05]   | Value at the composition root | `value_or`, `error_or` |

```cpp
#include <charconv>
#include <cstdint>
#include <expected>
#include <memory>
#include <string_view>
#include <system_error>

namespace rasm::imaging {

enum class Refusal : std::uint8_t {
    Malformed,
    Outside,
};

constexpr auto parse_size(std::string_view text) noexcept -> std::expected<std::uint32_t, Refusal> {
    std::uint32_t size{};
    const auto [end, code] = std::from_chars(std::to_address(text.begin()), std::to_address(text.end()), size);
    return code == std::errc::result_out_of_range                      ? std::unexpected{Refusal::Outside}
           : code != std::errc{} || end != std::to_address(text.end()) ? std::unexpected{Refusal::Malformed}
                                                                       : std::expected<std::uint32_t, Refusal>{size};
}

constexpr auto validate_size(std::uint32_t size) noexcept -> std::expected<std::uint32_t, Refusal> {
    return size >= 2 && size <= 256 ? std::expected<std::uint32_t, Refusal>{size} : std::unexpected{Refusal::Outside};
}

constexpr auto lattice_samples(std::string_view text) noexcept -> std::expected<std::uint64_t, Refusal> {
    return parse_size(text).and_then(validate_size).transform([](std::uint32_t size) { return std::uint64_t{size} * size * size; });
}

static_assert(lattice_samples("33").value_or(0) == 35'937 && !lattice_samples("1") && !lattice_samples("3x"));

}
```

`lattice_samples` counts the samples a Cube LUT's `LUT_3D_SIZE` value declares. `parse_size` keeps a number past `std::uint32_t` apart from malformed text through the `ec` of `std::from_chars`, `validate_size` binds on a parsed size alone, and `transform` cubes it in `std::uint64_t`. Each step stays inside `std::expected`, as an unwrap followed by a rewrap restates its failure handling.

### [06.2]-[REFUSALS]

Packages name their failures once and print them from typed values:
- Packages declare one refusal enumeration, a case per response a caller gives, and a failure with a subject is an aggregate of both
- One `std::formatter` per refusal and failure aggregate derives its text from label and fields, and a call site formats the value alone
- Fields print through their type's `std::formatter`, a label is spelled once beside its enumerator, and text no program prints goes
- Foreign failures stay `std::error_code`, compared against `std::errc` where a caller branches
- Calls into a throwing dependency take its non-throwing overload, else one function catches at the call and returns `std::expected`
- `throw` and members reporting by throwing (`at`, `value`, `std::stoi`) stay out of every unit
- No exception crosses a module interface, a C face, a thread entry, a coroutine frame, or a destructor
- `noexcept` states a fact about every callee (`bugprone-exception-escape`), and an exception leaving a `noexcept` function ends the process
- Refusals inside constant evaluation call a declared, undefined function, as `throw` fails to compile where exceptions are off
- Operations that can refuse run each check before their first write, a refusal leaving its subject as it was
- Use `references/results.md` for validation, workflows, accumulation, messages, and the entry point

### [06.3]-[ANTI_PATTERNS]

| [INDEX] | [WRONG_FORM]                                                      | [CORRECT_FORM]                                |
| :-----: | :---------------------------------------------------------------- | :-------------------------------------------- |
|  [01]   | `has_value()` test, then `*result`, between `std::expected` steps | `transform`, `and_then`, one test at an entry |
|  [02]   | `if (!step) return std::unexpected{step.error()};` per step       | `and_then` chain                              |
|  [03]   | `bool` return beside an output parameter                          | `std::expected<T, E>`                         |
|  [04]   | `value_or` with an arbitrary default hiding absence               | `std::expected` naming the refusal            |
|  [05]   | Message text built at the failing call                            | Refusal value, text from its `std::formatter` |
|  [06]   | Separate result and error fields, or a default on failure         | One `std::expected`                           |
|  [07]   | Fields meaningful together under one flag                         | `std::optional` of an aggregate, or a variant |
|  [08]   | Error code compared against an integer or message text            | `std::errc` or the refusal enumerator         |

Entry points (`main`, a C face entry, a host callback) test an outcome once and read `*result` or `error()` to translate it to their caller's vocabulary, as imperative code at the boundary.

Optional lookups inside a `noexcept` function test the optional and read it through `->` or `*`, as `std::optional`'s `and_then` and `transform` pass the throwing `value()` to their callable in both libraries (`bugprone-exception-escape`).

## [07]-[EFFECTS]

Programs keep I/O at a small boundary around a pure core: each decision is a pure function, and a C face entry, composition root, or host callback performs the effects it returns:
- Dependencies take the narrowest form a consumer reads: a value for a snapshot, a callable run on demand, an interface for a seam
- Configuration is one aggregate passed by `const&`, and inside a sender chain the receiver's environment supplies stop token and scheduler
- Deferred effects are `stdexec` senders (`just`, `then`, `let_value`, `when_all`), started by `sync_wait` or by `spawn` into a `counting_scope`
- Work every exit of a scope owes (a release, a rollback, a notification) is a destructor's, of an owner declared where that work becomes owed
- State a computation threads (a cache, an editing session, a random engine) is a value its caller passes, a transition returning its successor
- Libraries return outcomes, and the application composes retry, fallback, and caching around them, with no sleep or retry loop in a library
- Library code prints and logs nothing, and its host renders the outcomes it receives
- Symbols and classes bind at link time, never through a name string (`dlsym`, `NSClassFromString`, `NSSelectorFromString`)
- Use `references/effects.md` for isolation, injection, deferral, environment, scopes, and policies
- Use `references/state.md` for transitions, caches, engines, and loops

## [08]-[COMPILE_TIME]

Functions a constant expression can evaluate are `constexpr`, and a value that must exist before run time comes from `consteval`:
- Templates constrain each parameter by the narrowest standard concept their body calls, a declared concept on its second use
- Types a template refuses fail its constraint, and the refusal is an overload no call selects and a `requires` expression can read
- Template bodies reading no template parameter are a non-template function the template calls, one instance serving every type
- Tables a formula fills are `constexpr` values built by a lambda called in place
- Objects with static storage are `constexpr`, `constinit` where they change
- Packs index by position, bind through a structured binding pack, and reduce through a fold expression, `std::index_sequence` staying out
- Shared packages expand a tuple through `std::apply` over a fold, as `template for` builds under LLVM 23 alone
- `<cmath>` computations (`std::sqrt`, `std::fma`, `std::round`) are not `constexpr` in either library, and a table needing one fills at run time
- Use `references/compile-time.md` for checked literals, computed tables, constraints, and packs

## [09]-[SEQUENCES]

Containers follow their most frequent operation:

| [INDEX] | [OPERATION]                                | [CONTAINER]                                                 |
| :-----: | :----------------------------------------- | :---------------------------------------------------------- |
|  [01]   | Ordered reads, appends                     | `std::vector`, reserved once at a known count               |
|  [02]   | Count fixed at compile time                | `std::array`                                                |
|  [03]   | Keyed lookups, read more than written      | `std::flat_map`, `std::flat_set`                            |
|  [04]   | Keyed lookups under steady insert or erase | `std::unordered_map`, `std::map` where key order is read    |
|  [05]   | Constant lookups                           | Sorted `constexpr` `std::array`, `std::ranges::equal_range` |
|  [06]   | Insertion and removal at both ends         | `std::deque`                                                |
|  [07]   | Grid, or fixed-width chunks of a buffer    | One `std::vector` under a `std::mdspan`                     |

- Views transform and one `std::ranges::to` collects, as a collection between stages is a second pass
- Algorithms take a member pointer as projection in place of a comparator lambda reading one member
- Reductions take their named member (`fold_left`, `max`, `count_if`, `any_of`, `contains`), and a loop or fold restating one goes
- Positions in shared packages come from `std::views::zip(std::views::indices(std::ranges::size(range)), range)`, sized and common
- Parallel sequences come from `zip`, neighbors from `pairwise` or `adjacent`, and runs of one key from `chunk_by`
- Views borrow their range, and a pipeline over a temporary or a local returns collected values
- Views compute on each pass, and a result more than one consumer reads is collected once
- Order a consumer reads never comes from iterating an unordered container
- String-keyed hash maps take a transparent hash with `std::equal_to<>`, and a `std::string_view` finds without allocating
- Elements leave an owned sequence through `std::views::as_rvalue`
- `for` over a range stays where its body performs an effect per element
- Use `references/sequences.md` for projections, reductions, pipelines, positions, and moves

## [10]-[MEMORY]

Hot paths change in order: remove work, copies, and allocations, densify layout, fuse passes, then widen to more threads:
- Element types are small trivially copyable aggregates stored contiguously, their fields in descending alignment
- Fields one pass reads without their neighbors are an array of their own, and cold fields sit behind an index
- Allocations happen outside a loop: capacity is reserved once, and scratch storage belongs to a caller or a type and clears per call
- Functions take a `std::pmr::memory_resource` parameter where their caller picks the source of temporary storage
- Strings a C call or a formatter fills grow through `resize_and_overwrite`, which writes no zero fill
- Queues, caches, and buffers kept across calls hold a bound their owner passes
- Text on a hot path formats through `std::format_to_n` into caller storage and parses through `std::from_chars`
- Cold work on a hot path (a refusal, a log line, first-use work) is a `[[gnu::cold]]` function the path calls
- Run-time dispatch takes a batch: a virtual member or stored callable receives a `std::span`, never one element per call
- Values written by different threads are `alignas(std::hardware_destructive_interference_size)`
- Interference size is 256 under Apple clang 21 and 128 under LLVM 23, so a type aligned to it keeps one layout per family and stays off a C face
- Pointer arithmetic and raw subscripts stay out under `-Wunsafe-buffer-usage`, and libc++ hardening traps an index past a `std::span`
- Object bytes are read through `std::bit_cast` and `std::as_bytes`, wire order through `std::byteswap` against `std::endian`
- Use `references/memory.md` for layout, columns, handles, buffers, and checked arithmetic

## [11]-[CONCURRENCY]

Shared state has one owner, and work has a scope that joins it:
- Parallel loops run on threads their host keeps: `stdexec::bulk` on the caller's `exec::static_thread_pool`, `dispatch_apply_f`, `ParallelFor`
- State and its `std::mutex` are one type, each field marked `__attribute__((guarded_by(mutex_)))`, and `-Wthread-safety` proves each access
- Members taking the lock carry `__attribute__((locks_excluded(mutex_)))`, so a call made while holding it is a finding
- Locks are a `std::scoped_lock` over one mutex, which both libraries annotate as a scoped capability
- Xcode's libc++ leaves a `std::scoped_lock` over more than one mutex unannotated, and neither library annotates `std::unique_lock`
- Locked calls return a copy or a moved value, as a view or pointer into guarded state outlives its lock
- Waits are `std::atomic<T>::wait` on an epoch each wake source advances, and writers call `notify_one` or `notify_all` after their store
- Stop requests wake a waiter through a `std::stop_callback` advancing its epoch, as a condition variable's wait takes `std::unique_lock`
- Threads serving requests until their owner ends are a `std::jthread` member declared after the state it reads, taking a `std::stop_token`
- Stop requests flow from an owner to each worker it started
- Elements disjoint by index need no lock, and a shared counter is a `std::atomic`
- Values another thread can change are loaded once into a local, then tested and used from it
- Atomic orders are `relaxed` where a value publishes no other data, `release` with `acquire` where it does, `seq_cst` for one shared order
- Agents owning state process one message at a time on a `stdexec::run_loop`
- Frame paths sending no Objective-C message are `noexcept [[clang::nonblocking]]`, as `-Wfunction-effects` reports each send, lock, or allocation
- Reviews of a coroutine list each suspension point, what can run while it is suspended, and each value read before it and used after
- Use `references/concurrency.md` for parallel loops, guarded state, workers, and atomics
- Use `references/streams.md` for senders, sequences, agents, replies, and event sourcing

## [12]-[MODULES]

Preset `tree` turns `CMAKE_CXX_SCAN_FOR_MODULES` off for every family, so named modules build only in a target turning `CXX_SCAN_FOR_MODULES` on, which CMake 4.5 gives `import std` under Ninja with no `CXX_MODULE_STD` property. Such targets hold code the `llvm` family alone builds (suites, fuzz harnesses, tools), as CMake states no scan command for AppleClang and Xcode ships no `clang-scan-deps`. Each kind of unit has one job:

| [INDEX] | [UNIT]                 | [DECLARATION]             | [HOLDS]                                               |
| :-----: | :--------------------- | :------------------------ | :---------------------------------------------------- |
|  [01]   | Primary interface      | `export module m;`        | `export import :part;` for every interface partition  |
|  [02]   | Interface partition    | `export module m:part;`   | Exported declarations of one concept                  |
|  [03]   | Internal partition     | `module m:part;`          | Declarations units of `m` import and no consumer sees |
|  [04]   | Implementation unit    | `module m;`               | Definitions of functions an interface declares        |
|  [05]   | Global module fragment | `module;` then `#include` | Every header: shared packages, vcpkg packages, C      |

- Packages more than one family builds declare their face in headers, define it in sources every family compiles, and import no named module
- `import std;` follows the module declaration in each unit naming a standard member
- Includes sit in the fragment alone, as one after the module declaration attaches its header's declarations to the module
- Modules export no macro: `errno`, `stderr`, and `ckd_mul` come from a header in the global module fragment
- Interfaces re-export what importers call from a fragment header through `export using`, as Clang's reduced BMI drops it otherwise
- Exported names are declarations a consumer writes, and everything else stays attached to its module and unexported
- Packages declare namespace `rasm::<package>`, and source unit functions, variables, and types no header declares sit in an anonymous namespace
- `misc-use-internal-linkage` reports each such function, variable, or type outside one, and `-Wmissing-prototypes` each such function
- Header definitions are `inline`, `constexpr`, `consteval`, templates, or members, and headers hold no anonymous namespace
- `misc-definitions-in-headers` and `misc-anonymous-namespace-in-header` report a header breaking either
- Shared helper packages appear once a second package needs their code, never before
- Use `references/modules.md` for each unit and the header face

## [13]-[HOSTS]

Build families decide the compiler, library, and standard each unit sees. Portable packages sit at `libs/cpp/<field>/<package>`, OS packages at `libs/cpp/<os>/<package>`, and a vendor's package at `libs/cpp/<vendor>` with its concept folders inside:

| [INDEX] | [FAMILY] | [COMPILER]         | [LIBRARY]            | [STANDARD] | [BUILDS]                                       |
| :-----: | :------- | :----------------- | :------------------- | :--------- | :--------------------------------------------- |
|  [01]   | `llvm`   | LLVM 23.1.6        | Hidden static libc++ | C++26      | Portable, suites, fuzz targets                 |
|  [02]   | `xcode`  | Apple clang 21.0.0 | System libc++        | C++26      | Portable, `libs/cpp/macos/*`, `libs/cpp/rhino` |
|  [03]   | `unreal` | Apple clang 21.0.0 | System libc++        | C++20      | Portable packages an Unreal plug-in names      |

- On Linux, `unreal` builds with its engine SDK's clang and libc++
- Rhino SDK headers pass `std::shared_ptr` and `std::vector`, and Rhino code links Rhino's system libc++ through `xcode`, never `llvm`'s copy
- Standard library types cross no boundary between families, each family building its own copy of a package
- Code inside a host's tree follows that host's dialect: its containers, naming, and macros, with exceptions and RTTI off where it sets them off
- Metal shading units (`.metal`) take clang-format and the C++ section labels
- Use `references/hosts.md` for each family and dialect

### [13.1]-[OBJECTIVE_CPP]

Objective-C++ units build in `xcode` under ARC, follow every rule above, and hold Objective-C objects in C++ types:
- Objective-C objects a C++ member holds are strong references: copying its value retains, and its destructor releases
- References back to an owner are `__weak` members, which read `nil` once that owner ends, loaded once into a strong local per scope
- Core Foundation results of a `Create` or `Copy` function enter ARC through `CFBridgingRelease`
- Headers a C++ unit includes name no Objective-C type, and an owner defined in a `.mm` unit holds them
- Loops and thread entries creating Objective-C temporaries run inside `@autoreleasepool`
- Completion handlers run once on every path (`-Wcompletion-handler`)
- `@throw` and `@try` stay out, as Objective-C exceptions are programmer errors, and an `NSError**` result decodes into `std::expected` at its call
- Objects a host lends for one call (a display pipeline, a document object) stay in locals of the call receiving them

### [13.2]-[RHINO]

Rhino code builds in `xcode` against `rhino_sdk_cpp`'s newest tag, which mise installs at `RHINO_SDK_CPP_ROOT` apart from RhinoCommon's NuGet pin, so native features run in the tag's Rhino version, at its service release or later:
- SDK headers enter as system headers through the imported target's force-included preamble, never a wrapper header
- Units are Objective-C++ with `-fno-operator-names`, which the SDK's `Base.xcconfig` sets to keep `or` from being a reserved word
- Native code covers what RhinoCommon cannot reach, and a capability C# reaches stays in C#
- SDK types (`ON_3dPoint`, `ON_wString`, `ON_SimpleArray`) appear at SDK calls and convert to C face aggregates in one unit per concept
- SDK objects downcast through openNURBS `Cast` (`ON_NurbsCurve::Cast`), its null result entering as `std::optional<T&>` at the call
- Overrides keep the SDK's member names and mark each `override`
- Classes behind MFC guards stay out, and compute runs on the Metal device, as `CRhinoComputeShader` does nothing on a Mac
- Use `rhino:host` for a running Rhino and native stops in it

### [13.3]-[UNREAL]

Unreal code follows its engine:
- Plug-in code takes engine containers, `F`, `U`, `A`, `T`, `E`, and `I` prefixes, reflection macros, and C++20 without RTTI
- Unreal Build Tool compiles Mac modules as Objective-C++ with `-fexceptions` and Linux modules with `-fno-exceptions`
- Portable packages a plug-in builds are named in its `.uplugin` `nx.packages`, and engine types convert at the plug-in's calls into them
- Use `cpp:unreal` for debugging, Hot Reload, and logs of a running engine

## [14]-[C_ABI]

C faces are plain C headers, one per concept beside its units (`<concept>/<concept>.h`), as ClangSharp generates C# from them as freestanding C17:
- Headers include `<stdint.h>`, `<stddef.h>`, or their package's `"scripting/scripting.h"` alone and wrap declarations in `extern "C"` under `__cplusplus`
- Package includes name their path from the package folder (`"scripting/handles.hpp"`), the base directory of its header file sets
- `install(TARGETS)` puts the face file set under `${CMAKE_INSTALL_INCLUDEDIR}/<package>`, which exported targets and `.cps` files name as their include directory
- `scripting.h` holds the status, session, and aggregates every concept reads
- Headers enter `.mm` units and the generator alone, as a nullability qualifier is a `-Wnullability-extension` finding in a plain C or C++ unit
- Parameters are fixed-width integers, `double`, enumerations, nullability-qualified pointers, and plain aggregates of them
- `bool`, `char`, `long`, and `wchar_t` stay out, as their width, signedness, or C# mapping varies
- Entries carry `__attribute__((nothrow))` and a nullability qualifier on each pointer level, no other attribute, and return the package status
- Definitions in `.mm` units state `noexcept`, as `-Wmissing-exception-spec` reports a definition dropping the `nothrow` of its declaration
- Shared libraries export `_rasm_*` alone through the root tree's `-exported_symbol` link option, so entries keep default visibility
- Results leave through `_Nonnull` out parameters, and no text crosses, as C# adds the subject
- Names are `rasm_<package>_<operation>` for entries, `Rasm<Package><Kind>` for types, and `RASM_<PACKAGE>_<NAME>` for macros
- Enumerators take their enumeration's name as prefix (`RasmRhinoStatusDone`), as C enumerators share one scope
- Status is one plain enumeration, as Clang treats every enumeration as closed, and each refusal enumerator takes its status enumerator's value
- Pointer and count pairs become `std::span` values inside their entry, in one `#pragma clang unsafe_buffer_usage` region per entry
- Helpers take spans, as `custom-nullable-pointer` refuses a helper's pointer parameter
- Aggregates mirroring an SDK type (`ON_3dPoint`, `ON_UUID`, `ON_Xform`) assert size, alignment, and field offsets in the converting unit
- Engine objects cross as `{uint32_t index; uint32_t generation;}` handles into a pool whose generations start at 1
- Zeroed handles name nothing, and a stale handle returns `Missing`
- Callbacks are an `on(context, event)` entry and a `released(context)` entry, and `released` runs exactly once per registration answering `Done`
- Contexts pass to native code only when their registering entry answers `Done`, and a refusal leaves C# owning and freeing its context
- Pools are read again after each callback, as a callback can remove what its caller held
- `RASM_<PACKAGE>_ABI` states the face version, and the opening entry refuses `Unsupported` on a mismatch
- No C++ or Objective-C exception crosses an entry, and Metal objects cross unretained, valid for the call
- Use `references/c-abi.md` for exports, layout asserts, status, callbacks, handles, spans, and threads

```c
#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum RasmRhinoStatus {
    RasmRhinoStatusDone,
    RasmRhinoStatusDeclined,
    RasmRhinoStatusMissing,
    RasmRhinoStatusInvalid,
    RasmRhinoStatusOutside,
    RasmRhinoStatusMismatched,
    RasmRhinoStatusUnsupported,
} RasmRhinoStatus;

typedef struct RasmRhinoMetal {
    void* _Nonnull device;
    void* _Nonnull queue;
} RasmRhinoMetal;

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_display_metal(void* _Nonnull pipeline, RasmRhinoMetal* _Nonnull metal);

#ifdef __cplusplus
}
#endif
```

`display.h` declares `rasm_rhino_display_metal`, and the block repeats the status of `scripting.h` to stand alone. The entry writes its pipeline's Metal device and command queue at +0, which exist with or without a frame, and refuses `Unsupported` where the pipeline draws on another technology. Rhino's encoder stays off the face, as no SDK declaration states its pass format, and passes Rasm encodes on Rhino's device composite into its frame through `CRhinoDisplayEngine::DrawBitmap` with `PixelFormat::RGBA16F` or `RGBA32F`.

## [15]-[NUMERICS]

Numeric facts come from the host, package, or standard header that states them:
- Every family compiles `-ffp-contract=off`, and `a * b + c` rounds twice on every build, `std::fma(a, b, c)` fusing where a formula wants it
- `-ffast-math` stays off, keeping NaN, infinity, and signed zero as IEEE 754 states them
- Constants come from `<numbers>` (`std::numbers::pi_v<T>`), never a literal
- Tolerances and unit scales come from the document (`CRhinoDoc::AbsoluteTolerance()`), and computed values compare within a tolerance
- Kernels a host framework computes (MPSGraph FFT, top-k, arg-sort, cumulative sum, gather) are called, never written by hand
- Arithmetic an input can overflow goes through `ckd_add`, `ckd_sub`, or `ckd_mul` of `<stdckdint.h>` and returns an outcome
- Saturating members differ by library: Xcode's spells `std::add_sat` and `std::saturate_cast`, LLVM 23's `std::saturating_add` and `saturating_cast`
- Shared code saturates through `std::clamp` in the wide type before one narrowing, or refuses through `ckd_*`, as neither spelling builds in both
- Sizes and offsets multiply in their wide type, each operand widened before its operation
- Narrowing conversions follow a `std::in_range` test, and mixed-sign comparisons go through `std::cmp_less` and its siblings
- Interpolation takes `std::lerp` and `std::midpoint`, distance `std::hypot`, and bit work `<bit>` (`std::bit_ceil`, `std::countr_zero`)
- Use `references/memory.md` for checked arithmetic and byte order
