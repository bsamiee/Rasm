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
- [05]-[OWNERSHIP](references/ownership.md): Borrowing members as views, optional borrows, captures, and caller arenas
- [06]-[RESULTS](references/results.md): Validation, workflows, accumulation, foreign failures, messages, and the entry point
- [07]-[EFFECTS](references/effects.md): Isolation, injection, `stdexec` deferral, environment, scopes, and policies
- [08]-[STATE](references/state.md): Transitions, caches, engines held by value, and loops
- [09]-[STREAMS](references/streams.md): Senders, sequences, `run_loop` agents, replies, and event sourcing
- [10]-[LANGUAGE_FEATURES](references/language-features.md): Type parameters, static requirements, free functions, construction, literals, `std::source_location`
- [11]-[ATTRIBUTES](references/attributes.md): Required, allowed, and banned attributes, each with its reason
- [12]-[COMPILE_TIME](references/compile-time.md): Checked literals, computed tables, constraints, and packs
- [13]-[SEQUENCES](references/sequences.md): Projections, view pipelines, positions, and moved elements
- [14]-[MEMORY](references/memory.md): Field layout, column storage, generation handles, caller buffers, and checked arithmetic
- [15]-[CONCURRENCY](references/concurrency.md): Scoped workers, guarded state, and atomic waits
- [16]-[MODULES](references/modules.md): Module units, partitions, the global module fragment, and a header face
- [17]-[HOSTS](references/hosts.md): Build families, Objective-C++, the Rhino dialect, and the Unreal dialect
- [18]-[C_ABI](references/c-abi.md): Exports, layout asserts, status, callbacks, generation handles, text and spans, and threads
- [19]-[CHECKS](references/checks.md): Custom clang-tidy query checks, limits, warnings, and sanitizers

## [01]-[CURRENT_FORMS]

Forms recalled from an older standard take the member that replaced them, and `Both` marks a form Apple clang 21.0.0 with libc++ 22.1.6 and LLVM 23.1.6 each compile:

| [INDEX] | [OLDER_FORM]                                          | [CURRENT_FORM]                                               | [BUILDS] |
| :-----: | :---------------------------------------------------- | :----------------------------------------------------------- | :------- |
|  [01]   | CRTP base, one overload per `const` or `&&` qualifier | `this Self&& self` parameter, `std::forward_like`            | Both     |
|  [02]   | Recursive pack template, `std::index_sequence`        | Pack indexing `Ts...[0]`, binding pack `auto [... xs]`, fold | Both     |
|  [03]   | Tuple or brace list walked by an index sequence       | `template for` over a tuple, aggregate, or brace list        | LLVM 23  |
|  [04]   | Tag dispatch, `static_assert` over a trait in a body  | Concept, `requires`, `if constexpr (requires { ... })`       | Both     |
|  [05]   | Output parameter, `std::pair<T, bool>`, sentinel      | `std::optional`, `std::expected`, aggregate return           | Both     |
|  [06]   | Nullable `T*` parameter or return                     | `std::optional<T&>`                                          | Both     |
|  [07]   | `std::stoi`, `strtol`, `sscanf`, stream extraction    | `std::from_chars`, tested in an `if` binding its result      | Both     |
|  [08]   | Streams, `printf`, `std::to_string`, concatenation    | `std::format`, `std::print`, `std::format_to_n`              | Both     |
|  [09]   | `std::map` or `std::set` read more than written       | `std::flat_map`, `std::flat_set`                             | Both     |
|  [10]   | `std::visit` with a visitor class, `std::get`         | Member `visit` over an overload set of lambdas               | Both     |
|  [11]   | Pointer with a length, row and column arithmetic      | `std::span`, `std::mdspan` indexed `[row, column]`           | Both     |
|  [12]   | `= delete` beside a comment                           | `= delete("<reason>")`                                       | Both     |
|  [13]   | Loop pushing into a container, `std::accumulate`      | `std::ranges::to`, `append_range`, `std::ranges::fold_left`  | Both     |
|  [14]   | Fold seeded by an element or run from the back        | `std::ranges::fold_left_first`, `fold_right`                 | LLVM 23  |
|  [15]   | Counter beside a range                                | `std::views::enumerate`                                      | LLVM 23  |
|  [16]   | Index loop over neighbors or parallel arrays          | `std::views::pairwise`, `adjacent`, `zip`, `chunk_by`        | Both     |
|  [17]   | Ranges copied into one, every nth element by index    | `std::views::concat`, `stride`                               | LLVM 23  |

- Shared packages, which `xcode` and `llvm` both build, use `Both` rows, and an `LLVM 23` member stays in a unit `llvm` alone builds
- Units the `unreal` family builds hold C++20 members alone, the engine's standard
- Both libraries lack `function_ref`, `move_only_function`, `inplace_vector`, `generator`, `submdspan`, `<stdfloat>`, and `std::execution`
- Both libraries lack `views::chunk`, `slide`, `cartesian_product`, and `as_const`, and neither build has contracts or `<meta>` reflection
- Absent members come from the package implementing their proposal (`stdexec` for `std::execution`), never a weaker stand-in or a hand copy
- `std::span` from a braced list compiles under Apple's libc++ alone, as libc++ 23 lacks that constructor, and a list passes as `std::array`
- `trivially_relocatable_if_eligible` parses under Apple clang alone, as LLVM 23 lacks it, and no declaration spells it
- Every C++ rule belongs to clang-tidy, as ast-grep reads no C++
- Use `references/language-features.md` for declarations replacing a family of members
- Use `references/checks.md` for the check, warning, or sanitizer enforcing each rule

## [02]-[FUNCTIONS]

Function signatures are contracts: parameter types describe every value a function accepts, and its return type every outcome its caller handles. Callables take the form their use states:

| [INDEX] | [USE]                   | [FORM]                                                               |
| :-----: | :---------------------- | :------------------------------------------------------------------- |
|  [01]   | Called before return    | Template parameter constrained by `std::invocable`, `std::predicate` |
|  [02]   | Stored, copyable        | `std::function<R(Args...)>`                                          |
|  [03]   | Stored, move-only       | Type parameter of its owner                                          |
|  [04]   | Chosen at compile time  | Template constrained by a concept                                    |
|  [05]   | Arriving at run time    | Interface of pure virtual members behind `std::unique_ptr`           |
|  [06]   | Leading arguments fixed | `std::bind_front`, lambda capturing by value                         |
|  [07]   | Crossing a C face       | Function pointer beside a `void*` context                            |

- Members differing only in a number, flag, or applied function are one member taking it as a parameter
- Parameters order dependencies and configuration, then policy, then the value, and `std::bind_front` specializes them at a composition root
- Grouped inputs and outputs are named aggregates, and `std::pair` and `std::tuple` stay out of signatures
- Operations reading no private member are free functions in their type's namespace, found by argument-dependent lookup
- Discarded results of a `rasm::` function or an outcome type fail `bugprone-unused-return-value`, a `(void)` cast included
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
- `std::unreachable()` follows such a `switch` where every value comes from an enumerator or a decode refusing others
- Variants fold through member `visit` over one arm per alternative, and `std::get` and `std::get_if` stay out
- Structured bindings name fields a scope reads and `_` fields it discards, and a binding in an `if` condition tests its object
- Text differing by case is one expression choosing complete values or one `std::format` call, never fragments joined
- Reductions take their named algorithm (`fold_left`, `count_if`, `max`, `contains`), and a loop updating an accumulator restates one
- `throw` stays out of every unit, failures returning as values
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
|  [01]   | Closed set of labels                      | `enum class` over a stated underlying type                             |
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
- Move operations of a hand-written owner empty their source through `std::exchange`
- Types other objects point into (registered, intrusive, self-referential) delete copy and move with `= delete("<reason>")`
- Members are declared in lifetime order, an owner before each member borrowing from it
- Options are one aggregate with a default member initializer per field, set by designated initializers at its call
- `struct` holds fields no rule relates, `class` holds an invariant its private fields keep
- Flags with companion fields meaningful in one state become one alternative per state
- Layout and trait facts a wire format or a host relies on are a `static_assert` beside the type
- Unscoped `enum` stays at a C face, and type tests (`dynamic_cast`, `typeid`, `std::is_same_v` branches) become a variant arm or an overload

### [04.1]-[IMMUTABILITY]

Values are `const` once built, and a change builds a successor from an old value and the information the change needs:
- Fields stay non-`const`, as a `const` member deletes assignment, and immutability comes from `const` objects and functions returning successors
- Transitions take an old value by `const&` and return its successor, a local copy changed before its return staying pure
- `const` reaches the object alone: a pointer, `std::span`, or `std::shared_ptr<T>` member leaves its target writable
- Snapshots shared across threads hold values, `std::shared_ptr<const T>`, or `immer` collections, whose updates share unchanged nodes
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

| [INDEX] | [RELATION]                          | [TYPE]                                                            |
| :-----: | :---------------------------------- | :---------------------------------------------------------------- |
|  [01]   | Sole owner                          | Value member, `std::unique_ptr` for an incomplete or virtual type |
|  [02]   | Owners with unrelated lifetimes     | `std::shared_ptr<const T>`                                        |
|  [03]   | C handle                            | `std::unique_ptr<T, Deleter>`, filled through `std::out_ptr`      |
|  [04]   | Element of a pool reusing its slots | Index with a generation                                           |
|  [05]   | Borrow held by a member             | Reference or view to an owner declared before it                  |

- Members lending part of their object return a view (`std::span`, `std::string_view`, `std::mdspan`, `std::optional<T&>`)
- Lending members mark their object parameter `[[clang::lifetimebound]]`, one explicit object parameter serving `const` and mutable objects
- Parameters a call stores into another object take `[[clang::lifetime_capture_by(<object>)]]`
- Element references, iterators, and views end at their container's next insertion, erase, or move, and an index or key survives it
- Lambdas stored, posted, or returned capture by value or by move in an init-capture, `[&]` staying for a lambda called before its scope ends
- Callbacks an object registers with a longer-lived source are removed by a handle it holds as a member
- Coroutines take parameters by value and coroutine lambdas capture nothing, as a borrow or capture can end before the frame resumes
- No lock, reference into a container, or iterator is held across a suspension point
- Callees reading a shared object take `const T&`, as a `std::shared_ptr` copy is an atomic increment per call
- Objects a host adopts leave through `std::unique_ptr::release` at the call handing them over, and `new` appears nowhere else
- Use `references/ownership.md` for borrowing members, optional borrows, captures, and arenas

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
#include <cstdint>
#include <expected>

namespace rasm::tensors {

enum class Refusal : std::uint8_t {
    Empty,
    Outside,
};

struct Selection {
    std::uint32_t count;
    std::uint32_t kept;
};

constexpr auto elements(std::uint32_t count) noexcept -> std::expected<std::uint32_t, Refusal> {
    return count == 0 ? std::unexpected{Refusal::Empty} : std::expected<std::uint32_t, Refusal>{count};
}

constexpr auto top_k(std::uint32_t count, std::uint32_t kept) noexcept -> std::expected<Selection, Refusal> {
    return elements(count).and_then([kept](std::uint32_t present) {
        return kept == 0 || kept > present ? std::unexpected{Refusal::Outside} : std::expected<Selection, Refusal>{Selection{.count = present, .kept = kept}};
    });
}

}
```

`top_k` refuses an empty tensor before it reads `kept`, and each step stays inside `std::expected`, as an unwrap followed by a rewrap restates its failure handling.

### [06.2]-[REFUSALS]

Packages name their failures once and print them from typed values:
- Packages declare one refusal enumeration, a case per response a caller gives, and a failure with a subject is an aggregate of both
- One `std::formatter` per refusal and failure aggregate derives its text from label and fields, and a call site formats the value alone
- Fields print through their type's `std::formatter`, a label is spelled once beside its enumerator, and text no program prints goes
- Foreign failures stay `std::error_code`, compared against `std::errc` where a caller branches
- Calls into a throwing dependency take its non-throwing overload, else one function catches at that call and returns `std::expected`
- Members reporting by throwing (`at`, `value`, `std::stoi`) stay out of every unit
- No exception crosses a module interface, a C face, a thread entry, a coroutine frame, or a destructor
- `noexcept` states a fact about every callee, and an exception leaving a `noexcept` function ends the process
- Refusals inside constant evaluation call a declared, undefined function, as `throw` fails to compile where exceptions are off
- Operations that can refuse run each check before their first write, a refusal leaving its subject as it was
- Use `references/results.md` for validation, workflows, accumulation, messages, and the entry point

### [06.3]-[ANTI_PATTERNS]

| [INDEX] | [WRONG_FORM]                                                | [CORRECT_FORM]                                |
| :-----: | :---------------------------------------------------------- | :-------------------------------------------- |
|  [01]   | `has_value()` test followed by `*result` or `value()`       | `transform`, `and_then`, `value_or`           |
|  [02]   | `if (!step) return std::unexpected{step.error()};` per step | `and_then` chain                              |
|  [03]   | `bool` return beside an output parameter                    | `std::expected<T, E>`                         |
|  [04]   | `value_or` with an arbitrary default hiding absence         | `std::expected` naming the refusal            |
|  [05]   | Message text built at the failing call                      | Refusal value, text from its `std::formatter` |
|  [06]   | Separate result and error fields, or a default on failure   | One `std::expected`                           |
|  [07]   | Fields meaningful together under one flag                   | `std::optional` of an aggregate, or a variant |
|  [08]   | Error code compared against an integer or message text      | `std::errc` or the refusal enumerator         |

## [07]-[EFFECTS]

Programs keep I/O at a small boundary around a pure core: each decision is a pure function, and a C face entry, composition root, or host callback performs the effects it returns:
- Dependencies take the narrowest form a consumer reads: a value for a snapshot, a callable run on demand, an interface for a seam
- Configuration is one aggregate passed by `const&`, and inside a sender chain the receiver's environment supplies stop token and scheduler
- Deferred effects are `stdexec` senders (`just`, `then`, `let_value`, `when_all`), run once `sync_wait` or `spawn` into a `counting_scope` starts them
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
|  [05]   | Constant lookups                           | Sorted `constexpr` `std::array`, `std::ranges::lower_bound` |
|  [06]   | Insertion and removal at both ends         | `std::deque`                                                |
|  [07]   | Grid, or fixed-width chunks of a buffer    | One `std::vector` under a `std::mdspan`                     |

- Views transform and one `std::ranges::to` collects, as a collection between stages is a second pass
- Algorithms take a member pointer as projection in place of a comparator lambda reading one member
- Reductions take their named member (`fold_left`, `max`, `count_if`, `any_of`, `contains`), and a fold restating one goes
- Positions in shared packages come from `std::views::zip(std::views::iota(0uz), range)`, as `enumerate` builds under LLVM 23 alone
- Parallel sequences come from `zip`, neighbors from `pairwise` or `adjacent`, and runs of one key from `chunk_by`
- Views borrow their range, and a pipeline over a temporary or a local returns collected values
- Views compute on each pass, and a result more than one consumer reads is collected once
- Order a consumer reads never comes from iterating an unordered container
- String-keyed hash maps take a transparent hash with `std::equal_to<>`, and a `std::string_view` finds without allocating
- Elements leave an owned sequence through `std::views::as_rvalue`
- `for` over a range stays where its body performs an effect per element
- Use `references/sequences.md` for projections, pipelines, positions, and moves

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
- Pointer arithmetic and raw subscripts stay out under `-Wunsafe-buffer-usage`, and libc++ hardening traps an index past a `std::span`
- Object bytes are read through `std::bit_cast` and `std::as_bytes`, wire order through `std::byteswap` against `std::endian`
- Use `references/memory.md` for layout, columns, handles, buffers, and checked arithmetic

## [11]-[CONCURRENCY]

Shared state has one owner, and work has a scope that joins it:
- State and its `std::mutex` are one type, each field marked `__attribute__((guarded_by(mutex_)))`, and `-Wthread-safety` proves each access
- Locks are `std::scoped_lock` or `std::lock_guard`, which libc++ annotates, and `std::unique_lock`, which carries no annotation, stays out
- Locked calls return a copy or a moved value, as a view or pointer into guarded state outlives its lock
- Waits are `std::atomic<T>::wait` on the last value seen, and writers call `notify_one` or `notify_all` after their store
- Stop requests wake a waiter through a `std::stop_callback` that stores and notifies, as a condition variable's wait takes `std::unique_lock`
- Threads are `std::jthread` objects declared after the state they borrow, each callable taking a `std::stop_token` first
- Stop requests flow from an owner to each worker it started
- Elements disjoint by index need no lock, and a shared counter is a `std::atomic`
- Values another thread can change are loaded once into a local, then tested and used from it
- Atomic orders are `relaxed` where a value publishes no other data, `release` with `acquire` where it does, `seq_cst` for one shared order
- Agents owning state process one message at a time on a `stdexec::run_loop`, and parallel work schedules on `exec::static_thread_pool`
- Functions a render callback reaches are `[[clang::nonblocking]]`, and `-Wfunction-effects` reports a lock, allocation, or throw inside
- Reviews of a coroutine list each suspension point, what can run while it is suspended, and each value read before it and used after
- Use `references/concurrency.md` for scoped workers, guarded state, and waits
- Use `references/streams.md` for senders, sequences, agents, replies, and event sourcing

## [12]-[MODULES]

Named modules build in the `llvm` family alone, as CMake's `import std` covers Clang with libc++ under Ninja, AppleClang falls outside it, Xcode ships no `clang-scan-deps`, and `unreal` turns scanning off. Each kind of unit has one job:

| [INDEX] | [UNIT]                 | [DECLARATION]             | [HOLDS]                                               |
| :-----: | :--------------------- | :------------------------ | :---------------------------------------------------- |
|  [01]   | Primary interface      | `export module m;`        | `export import :part;` for every interface partition  |
|  [02]   | Interface partition    | `export module m:part;`   | Exported declarations of one concept                  |
|  [03]   | Internal partition     | `module m:part;`          | Declarations units of `m` import and no consumer sees |
|  [04]   | Implementation unit    | `module m;`               | Definitions of functions an interface declares        |
|  [05]   | Global module fragment | `module;` then `#include` | Headers supplying macros or C declarations alone      |

- Packages another family builds declare their face in headers and define it in sources every family compiles
- Interface units re-export that face by `using` where the family compiles modules, one definition serving both
- `import std;` follows the module declaration once per module unit
- Modules export no macro: `errno`, `SIGTERM`, and `ckd_add` come from a header in the global module fragment
- Exported names are declarations a consumer writes, and everything else stays attached to its module and unexported
- Packages declare namespace `rasm::<package>`, and definitions no header declares sit in an anonymous namespace (`-Wmissing-prototypes`)
- Shared helper packages appear once a second package needs their code, never before
- Use `references/modules.md` for each unit and the header face

## [13]-[HOSTS]

Build families decide the compiler, library, and standard each unit sees, and portable packages sit at `libs/cpp/<field>/<package>`:

| [INDEX] | [FAMILY] | [COMPILER]         | [LIBRARY]            | [STANDARD]          | [BUILDS]                                           |
| :-----: | :------- | :----------------- | :------------------- | :------------------ | :------------------------------------------------- |
|  [01]   | `llvm`   | LLVM 23.1.6        | Hidden static libc++ | C++26, `import std` | Portable, suites, fuzz targets                     |
|  [02]   | `xcode`  | Apple clang 21.0.0 | System libc++        | C++26               | Portable, `libs/cpp/macos/*`, `libs/cpp/rhino/*/*` |
|  [03]   | `unreal` | Engine's clang     | Engine's or system   | C++20               | Portable packages an Unreal plug-in names          |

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
- Objects a host lends at +0 for one callback (Rhino's Metal device, queue, and encoder) stay in that callback's locals

### [13.2]-[RHINO]

Rhino code builds in `xcode` against the SDK `RhinoVersion` pins:
- SDK headers enter as system headers through the imported target's force-included preamble, never a wrapper header
- Units are Objective-C++ with `-fno-operator-names`, as the SDK uses `or` as an identifier
- Native code covers what RhinoCommon cannot reach, and a capability C# reaches stays in C#
- SDK types (`ON_3dPoint`, `ON_wString`, `ON_SimpleArray`) appear at SDK calls and convert to C face aggregates in one unit per concept
- SDK objects downcast through openNURBS `Cast` (`ON_NurbsCurve::Cast`), its null result entering as `std::optional<T&>` at the call
- Overrides keep the SDK's member names and mark each `override`
- Classes behind MFC guards stay out, and compute runs on the Metal device, as `CRhinoComputeShader` does nothing on a Mac
- Use `rhino:host` for a running Rhino and native stops in it

### [13.3]-[UNREAL]

Unreal code follows its engine:
- Plug-in code takes engine containers, `F`, `U`, `A`, `T`, `E`, and `I` prefixes, reflection macros, and C++20 without exceptions or RTTI
- Portable packages a plug-in builds are named in its `.uplugin` `nx.packages`, and engine types convert at the plug-in's calls into them
- Use `cpp:unreal` for debugging, Hot Reload, and logs of a running engine

## [14]-[C_ABI]

C faces are plain C headers, one per concept (`include/rasm/<package>/<concept>.h`), as ClangSharp generates C# from them as freestanding C17:
- Headers include `<stdint.h>` and `<stddef.h>` alone and wrap declarations in an `extern "C"` block under `__cplusplus`
- Parameters are fixed-width integers, `double`, enumerations, nullability-qualified pointers, and plain aggregates of them
- `bool`, `char`, `long`, and `wchar_t` stay out, as their width, signedness, or C# mapping varies
- Entries are `__attribute__((visibility("default"), warn_unused_result, nothrow))` and return the package status, every other symbol hidden
- Results leave through `_Nonnull` out parameters, and no text crosses, as C# adds the subject
- Names are `rasm_<package>_<operation>` for entries, `Rasm<Package><Kind>` for types, and `RASM_<PACKAGE>_<NAME>` for macros
- Enumerators take their enumeration's name as prefix, as C enumerators share one scope
- Status is one `enum_extensibility(closed)` enumeration, and one exhaustive `switch` maps each refusal onto it
- Pointer and count pairs become a `std::span` once, inside one `#pragma clang unsafe_buffer_usage` region per decoded element type
- Aggregates mirroring an SDK type (`ON_3dPoint`, `ON_UUID`, `ON_Xform`) assert size, alignment, and field offsets in the converting unit
- Engine objects cross as `{uint32_t index; uint32_t generation;}` handles into a pool, and a stale handle returns `Missing`
- Callbacks are an `on(context, event)` entry and a `released(context)` entry, the context freed in `released` alone
- Pools are read again after each callback, as a callback can remove what its caller held
- `RASM_<PACKAGE>_ABI` states the face version, and the opening entry refuses `Unsupported` on a mismatch
- No C++ or Objective-C exception crosses an entry, and Metal objects cross unretained, valid for the call
- Use `references/c-abi.md` for exports, layout asserts, status, callbacks, handles, spans, and threads

```cpp
#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum __attribute__((enum_extensibility(closed))) RasmRhinoStatus {
    RasmRhinoStatusDone,
    RasmRhinoStatusDeclined,
    RasmRhinoStatusMissing,
    RasmRhinoStatusInvalid,
    RasmRhinoStatusOutside,
    RasmRhinoStatusMismatched,
    RasmRhinoStatusUnsupported,
} RasmRhinoStatus;

typedef struct RasmRhinoMetal {
    void* _Nullable device;
    void* _Nullable queue;
    void* _Nullable encoder;
} RasmRhinoMetal;

__attribute__((visibility("default"), warn_unused_result, nothrow)) RasmRhinoStatus rasm_rhino_display_metal(void* _Nonnull pipeline, RasmRhinoMetal* _Nonnull metal);

#ifdef __cplusplus
}
#endif
```

`rasm_rhino_display_metal` writes its pipeline's Metal device, queue, and encoder at +0, each null where the pipeline draws on another technology or encodes no frame.

## [15]-[NUMERICS]

Numeric facts come from the host, package, or standard header that states them:
- Every family compiles `-ffp-contract=off`, and `a * b + c` rounds twice on every build, `std::fma(a, b, c)` fusing where a formula wants it
- `-ffast-math` stays off, keeping NaN, infinity, and signed zero as IEEE 754 states them
- Constants come from `<numbers>` (`std::numbers::pi_v<T>`), never a literal
- Tolerances and unit scales come from the document (`CRhinoDoc::AbsoluteTolerance()`), and computed values compare within a tolerance
- Kernels a host framework computes (MPSGraph FFT, top-k, arg-sort, cumulative sum, gather) are called, never written by hand
- Arithmetic an input can overflow goes through `ckd_add`, `ckd_sub`, or `ckd_mul` of `<stdckdint.h>` and returns an outcome
- Channel values saturate through `std::add_sat` and `std::saturate_cast`
- Sizes and offsets multiply in their wide type, each operand widened before its operation
- Narrowing conversions follow a `std::in_range` test, and mixed-sign comparisons go through `std::cmp_less` and its siblings
- Interpolation takes `std::lerp` and `std::midpoint`, distance `std::hypot`, and bit work `<bit>` (`std::bit_ceil`, `std::countr_zero`)
- Use `references/memory.md` for checked arithmetic and byte order
